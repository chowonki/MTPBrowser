using System.Collections.ObjectModel;
using System.Diagnostics;
using System.IO;
using System.Windows;
using MediaDevices;
using MtpExplorer.Models;
using MtpExplorer.ViewModels;

namespace MtpExplorer.Services;

public enum ConflictChoice
{
    Replace,
    Skip,
    KeepBoth,
}

public sealed record ConflictRequest(string Name, bool IsFolder, string DestinationName, int Remaining);

public sealed record ConflictAnswer(ConflictChoice Choice, bool ApplyToAll);

/// <summary>복사 창에 한 줄로 보이는 작업 하나.</summary>
public sealed class TransferOperation : ObservableObject
{
    private readonly Stopwatch _clock = Stopwatch.StartNew();
    private long _doneBytes;
    private int _doneItems;
    private string _currentName = "";
    private string _phase;
    private bool _isPreparing = true;
    private double _speed;
    private long _lastBytes;
    private double _lastTime;

    public TransferOperation(string verb, string sourceName, string destinationName)
    {
        Verb = verb;
        SourceName = sourceName;
        DestinationName = destinationName;
        _phase = "준비 중...";
    }

    public string Verb { get; }
    public string SourceName { get; }
    public string DestinationName { get; }
    public CancellationTokenSource Cancellation { get; } = new();
    public CancellationToken Token => Cancellation.Token;

    public long TotalBytes { get; set; }
    public int TotalItems { get; set; }
    public TimeSpan Elapsed => _clock.Elapsed;

    public long DoneBytes => Interlocked.Read(ref _doneBytes);
    public int DoneItems => _doneItems;

    public void AddBytes(long count) => Interlocked.Add(ref _doneBytes, count);
    public void ItemDone() => Interlocked.Increment(ref _doneItems);

    public string CurrentName { get => _currentName; set => _currentName = value; }

    public bool IsPreparing { get => _isPreparing; set { _isPreparing = value; } }

    // ── 화면 표시용 (UI 타이머가 Tick()을 부를 때 갱신) ─────────────────

    public string Title => TotalItems > 0
        ? $"{TotalItems}개 항목 {Verb} 중"
        : $"항목 {Verb} 중";

    public string Route => $"원본: {SourceName}   대상: {DestinationName}";

    public string Phase => _phase;

    public double Percent => TotalBytes > 0 ? Math.Clamp(DoneBytes * 100.0 / TotalBytes, 0, 100) : 0;
    public string PercentText => IsPreparing ? "계산 중..." : $"{Math.Floor(Percent)}% 완료";
    public bool IsIndeterminate => IsPreparing;

    public string SpeedText => _speed > 0 ? $"속도: {Format.Speed(_speed)}" : "";

    public string DetailName => string.IsNullOrEmpty(CurrentName) ? "" : $"이름: {CurrentName}";

    public string RemainingText
    {
        get
        {
            if (IsPreparing || _speed <= 0 || TotalBytes <= 0) return "남은 시간: 계산 중...";
            var left = Math.Max(TotalBytes - DoneBytes, 0) / _speed;
            return $"남은 시간: {Format.Duration(TimeSpan.FromSeconds(left))}";
        }
    }

    public string ItemsLeftText => TotalItems > 0
        ? $"남은 항목: {Math.Max(TotalItems - DoneItems, 0)}개 ({Format.Size(Math.Max(TotalBytes - DoneBytes, 0))})"
        : "";

    public void Tick()
    {
        var now = _clock.Elapsed.TotalSeconds;
        var bytes = DoneBytes;
        var dt = now - _lastTime;
        if (dt >= 0.5)
        {
            var instant = (bytes - _lastBytes) / dt;
            _speed = _speed <= 0 ? instant : _speed * 0.7 + instant * 0.3;
            _lastBytes = bytes;
            _lastTime = now;
        }
        _phase = IsPreparing ? "항목을 확인하는 중..." : "";
        OnPropertyChanged(string.Empty);
    }

    public void Cancel() => Cancellation.Cancel();
}

/// <summary>스트림을 읽고 쓰는 만큼 진행률에 더하고, 취소되면 멈춥니다.</summary>
internal sealed class ProgressStream : Stream
{
    private readonly Stream _inner;
    private readonly TransferOperation _op;

    public ProgressStream(Stream inner, TransferOperation op)
    {
        _inner = inner;
        _op = op;
    }

    public long Transferred { get; private set; }

    public override bool CanRead => _inner.CanRead;
    public override bool CanSeek => _inner.CanSeek;
    public override bool CanWrite => _inner.CanWrite;
    public override long Length => _inner.Length;
    public override long Position { get => _inner.Position; set => _inner.Position = value; }

    public override void Flush() => _inner.Flush();

    public override int Read(byte[] buffer, int offset, int count)
    {
        _op.Token.ThrowIfCancellationRequested();
        var n = _inner.Read(buffer, offset, count);
        Transferred += n;
        _op.AddBytes(n);
        return n;
    }

    public override void Write(byte[] buffer, int offset, int count)
    {
        _op.Token.ThrowIfCancellationRequested();
        _inner.Write(buffer, offset, count);
        Transferred += count;
        _op.AddBytes(count);
    }

    public override long Seek(long offset, SeekOrigin origin) => _inner.Seek(offset, origin);
    public override void SetLength(long value) => _inner.SetLength(value);

    protected override void Dispose(bool disposing)
    {
        if (disposing) _inner.Dispose();
        base.Dispose(disposing);
    }
}

public sealed class TransferResult
{
    public bool Cancelled { get; set; }
    public int Skipped { get; set; }
    public List<string> Errors { get; } = new();

    /// <summary>내려받기일 때, 최상위 항목들이 저장된 PC 경로.</summary>
    public List<string> LocalPaths { get; } = new();

    public bool Clean => !Cancelled && Skipped == 0 && Errors.Count == 0;
}

/// <summary>PC ↔ 휴대폰, 휴대폰 ↔ 휴대폰 복사·이동과 삭제.</summary>
public sealed class TransferEngine
{
    public static TransferEngine Instance { get; } = new();

    /// <summary>진행 중인 작업 (복사 창이 지켜봅니다).</summary>
    public ObservableCollection<TransferOperation> Active { get; } = new();

    /// <summary>이름이 겹칠 때 사용자에게 묻는 함수 (UI가 설정).</summary>
    public Func<ConflictRequest, ConflictAnswer>? ConflictResolver { get; set; }

    private sealed record PlanEntry(string Relative, bool IsDirectory, long Size, string Source, DateTime? Modified);

    // ── 휴대폰으로 올리기 ─────────────────────────────────────

    public async Task<TransferResult> UploadAsync(IReadOnlyList<string> localPaths, DeviceEntry device, string destDir,
        string destName, bool moveSources = false)
    {
        var op = Begin(moveSources ? "이동" : "복사", SourceLabel(localPaths), destName);
        var result = new TransferResult();
        try
        {
            var plan = await Task.Run(() => PlanLocal(localPaths, op.Token));
            Prepared(op, plan);
            await UploadPlanAsync(op, result, plan, device, destDir);

            if (moveSources && result.Clean)
            {
                foreach (var p in localPaths)
                {
                    try
                    {
                        if (Directory.Exists(p)) Directory.Delete(p, true);
                        else File.Delete(p);
                    }
                    catch (Exception ex)
                    {
                        result.Errors.Add($"{Path.GetFileName(p)}: {ex.Message}");
                    }
                }
            }
        }
        catch (OperationCanceledException)
        {
            result.Cancelled = true;
        }
        catch (Exception ex)
        {
            result.Errors.Add(ex.Message);
        }
        finally
        {
            End(op);
        }
        return result;
    }

    // ── PC로 내려받기 ──────────────────────────────────────────

    public async Task<TransferResult> DownloadAsync(DeviceEntry device, IReadOnlyList<FileItem> items, string localDir,
        string destName, bool askConflicts = true, string verb = "복사")
    {
        var op = Begin(verb, device.Name, destName);
        var result = new TransferResult();
        try
        {
            var plan = await PlanRemoteAsync(device, items, op);
            Prepared(op, plan);
            await DownloadPlanAsync(op, result, plan, device, localDir, askConflicts);
        }
        catch (OperationCanceledException)
        {
            result.Cancelled = true;
        }
        catch (Exception ex)
        {
            result.Errors.Add(ex.Message);
        }
        finally
        {
            End(op);
        }
        return result;
    }

    // ── 휴대폰 안 / 휴대폰 사이 복사·이동 (PC 임시 폴더를 거침) ──────────────

    public async Task<TransferResult> CopyBetweenAsync(DeviceEntry source, IReadOnlyList<FileItem> items,
        DeviceEntry target, string destDir, string destName, bool move)
    {
        var op = Begin(move ? "이동" : "복사", source.Name, destName);
        var result = new TransferResult();
        var temp = Path.Combine(Path.GetTempPath(), "MTPExplorer", "copy", Guid.NewGuid().ToString("N"));
        try
        {
            var plan = await PlanRemoteAsync(source, items, op);
            // 내려받기 + 올리기 두 번 옮기므로 진행률은 두 배
            op.TotalItems = Math.Max(plan.Count(p => !p.IsDirectory), 1);
            op.TotalBytes = Math.Max(plan.Sum(p => p.Size) * 2, 1);
            op.IsPreparing = false;

            Directory.CreateDirectory(temp);
            var downloaded = new TransferResult();
            await DownloadPlanAsync(op, downloaded, plan, source, temp, askConflicts: false, countItems: false);
            result.Errors.AddRange(downloaded.Errors);
            if (downloaded.Cancelled) throw new OperationCanceledException();

            var localPlan = PlanLocal(downloaded.LocalPaths, op.Token);
            await UploadPlanAsync(op, result, localPlan, target, destDir);

            if (move && result.Clean)
            {
                foreach (var item in items)
                {
                    try
                    {
                        await DeleteOneAsync(source, item);
                    }
                    catch (Exception ex)
                    {
                        result.Errors.Add($"{item.Name}: {ex.Message}");
                    }
                }
            }
        }
        catch (OperationCanceledException)
        {
            result.Cancelled = true;
        }
        catch (Exception ex)
        {
            result.Errors.Add(ex.Message);
        }
        finally
        {
            End(op);
            try { Directory.Delete(temp, true); } catch { /* 임시 폴더 정리 실패는 무시 */ }
        }
        return result;
    }

    // ── 삭제 ─────────────────────────────────────────────────

    public async Task<TransferResult> DeleteAsync(DeviceEntry device, IReadOnlyList<FileItem> items)
    {
        var op = Begin("삭제", device.Name, device.Name);
        op.TotalItems = items.Count;
        op.IsPreparing = false;
        var result = new TransferResult();
        try
        {
            foreach (var item in items)
            {
                op.Token.ThrowIfCancellationRequested();
                op.CurrentName = item.Name;
                try
                {
                    await DeleteOneAsync(device, item);
                }
                catch (Exception ex)
                {
                    result.Errors.Add($"{item.Name}: {ex.Message}");
                }
                op.ItemDone();
                op.AddBytes(1);
            }
        }
        catch (OperationCanceledException)
        {
            result.Cancelled = true;
        }
        finally
        {
            End(op);
        }
        return result;
    }

    private static Task DeleteOneAsync(DeviceEntry device, FileItem item)
        => device.RunAsync(md =>
        {
            if (item.IsFolder) md.DeleteDirectory(item.Path!, true);
            else md.DeleteFile(item.Path!);
        });

    // ── 내부 구현 ───────────────────────────────────────────────

    private TransferOperation Begin(string verb, string source, string dest)
    {
        var op = new TransferOperation(verb, source, dest);
        Active.Add(op);
        return op;
    }

    private void End(TransferOperation op)
    {
        Active.Remove(op);
    }

    private static void Prepared(TransferOperation op, List<PlanEntry> plan)
    {
        op.TotalItems = Math.Max(plan.Count(p => !p.IsDirectory), plan.Count == 0 ? 0 : 1);
        op.TotalBytes = Math.Max(plan.Sum(p => p.Size), 1);
        op.IsPreparing = false;
    }

    private static string SourceLabel(IReadOnlyList<string> paths)
    {
        var parent = paths.Count > 0 ? Path.GetDirectoryName(paths[0]) : null;
        return string.IsNullOrEmpty(parent) ? "PC" : Path.GetFileName(parent.TrimEnd('\\')) is { Length: > 0 } n ? n : parent;
    }

    private static List<PlanEntry> PlanLocal(IReadOnlyList<string> paths, CancellationToken token)
    {
        var plan = new List<PlanEntry>();
        foreach (var path in paths)
        {
            token.ThrowIfCancellationRequested();
            var name = Path.GetFileName(path.TrimEnd('\\'));
            if (Directory.Exists(path))
            {
                plan.Add(new PlanEntry(name, true, 0, path, null));
                AddLocalDir(plan, path, name, token);
            }
            else if (File.Exists(path))
            {
                var fi = new FileInfo(path);
                plan.Add(new PlanEntry(name, false, fi.Length, path, fi.LastWriteTime));
            }
        }
        return plan;
    }

    private static void AddLocalDir(List<PlanEntry> plan, string dir, string relative, CancellationToken token)
    {
        foreach (var sub in Directory.EnumerateFileSystemEntries(dir).Order(NaturalStringComparerAdapter.Instance))
        {
            token.ThrowIfCancellationRequested();
            var name = Path.GetFileName(sub);
            var rel = relative + "\\" + name;
            if (Directory.Exists(sub))
            {
                plan.Add(new PlanEntry(rel, true, 0, sub, null));
                AddLocalDir(plan, sub, rel, token);
            }
            else
            {
                var fi = new FileInfo(sub);
                plan.Add(new PlanEntry(rel, false, fi.Length, sub, fi.LastWriteTime));
            }
        }
    }

    private static async Task<List<PlanEntry>> PlanRemoteAsync(DeviceEntry device, IReadOnlyList<FileItem> items, TransferOperation op)
    {
        var plan = new List<PlanEntry>();
        foreach (var item in items)
        {
            op.Token.ThrowIfCancellationRequested();
            if (item.IsFolder)
            {
                plan.Add(new PlanEntry(item.Name, true, 0, item.Path!, item.Modified));
                await AddRemoteDirAsync(device, plan, item.Path!, item.Name, op);
            }
            else if (item.IsFile)
            {
                plan.Add(new PlanEntry(item.Name, false, (long)item.Size, item.Path!, item.Modified));
            }
        }
        return plan;
    }

    private static async Task AddRemoteDirAsync(DeviceEntry device, List<PlanEntry> plan, string path, string relative, TransferOperation op)
    {
        op.CurrentName = relative;
        var children = await device.RunAsync(md => md.GetDirectoryInfo(path).EnumerateFileSystemInfos()
            .Select(i => (i.Name, i.FullName, IsDir: IsDirectory(i), Size: (long)i.Length, i.LastWriteTime))
            .ToList(), op.Token);

        foreach (var child in children)
        {
            op.Token.ThrowIfCancellationRequested();
            var rel = relative + "\\" + child.Name;
            if (child.IsDir)
            {
                plan.Add(new PlanEntry(rel, true, 0, child.FullName, child.LastWriteTime));
                await AddRemoteDirAsync(device, plan, child.FullName, rel, op);
            }
            else
            {
                plan.Add(new PlanEntry(rel, false, child.Size, child.FullName, child.LastWriteTime));
            }
        }
    }

    public static bool IsDirectory(MediaFileSystemInfo info)
        => info is MediaDirectoryInfo || info.Attributes.HasFlag(MediaFileAttributes.Directory);

    private async Task UploadPlanAsync(TransferOperation op, TransferResult result, List<PlanEntry> plan,
        DeviceEntry device, string destDir)
    {
        // 대상 폴더별 기존 이름 목록 (MTP 호출 수를 줄이기 위해 한 번만 조회)
        var listings = new Dictionary<string, HashSet<string>>(StringComparer.OrdinalIgnoreCase);
        async Task<HashSet<string>> NamesIn(string dir)
        {
            if (listings.TryGetValue(dir, out var set)) return set;
            set = await device.RunAsync(md => new HashSet<string>(
                md.GetFileSystemEntries(dir).Select(PathUtil.FileName), StringComparer.OrdinalIgnoreCase), op.Token);
            listings[dir] = set;
            return set;
        }

        // 원본 상대 경로 → 실제로 만든 대상 경로 (둘 다 유지로 이름이 바뀔 수 있음)
        var mapped = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        var skippedDirs = new List<string>();
        ConflictAnswer? applyAll = null;
        var conflictsLeft = 0;

        foreach (var entry in plan)
        {
            op.Token.ThrowIfCancellationRequested();
            if (skippedDirs.Any(d => entry.Relative.StartsWith(d + "\\", StringComparison.OrdinalIgnoreCase)))
                continue;

            var name = PathUtil.FileName(entry.Relative);
            var relParent = entry.Relative.Contains('\\') ? entry.Relative[..entry.Relative.LastIndexOf('\\')] : null;
            var parentRemote = relParent is null ? destDir : mapped[relParent];
            op.CurrentName = name;

            try
            {
                var existing = await NamesIn(parentRemote);

                if (entry.IsDirectory)
                {
                    var target = PathUtil.Combine(parentRemote, name);
                    if (!existing.Contains(name))
                    {
                        await device.RunAsync(md => md.CreateDirectory(target), op.Token);
                        existing.Add(name);
                        listings[target] = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
                    }
                    // 같은 이름 폴더가 있으면 탐색기처럼 합칩니다.
                    mapped[entry.Relative] = target;
                    continue;
                }

                var finalName = name;
                if (existing.Contains(name))
                {
                    var answer = applyAll ?? Ask(new ConflictRequest(name, false, PathUtil.FileName(parentRemote), conflictsLeft));
                    if (answer.ApplyToAll) applyAll = answer;
                    switch (answer.Choice)
                    {
                        case ConflictChoice.Skip:
                            result.Skipped++;
                            op.AddBytes(entry.Size);
                            op.ItemDone();
                            continue;
                        case ConflictChoice.KeepBoth:
                            finalName = PathUtil.UniqueName(name, existing.Contains, isFile: true);
                            break;
                        case ConflictChoice.Replace:
                            var old = PathUtil.Combine(parentRemote, name);
                            await device.RunAsync(md => md.DeleteFile(old), op.Token);
                            existing.Remove(name);
                            break;
                    }
                }

                var destPath = PathUtil.Combine(parentRemote, finalName);
                await device.Gate.WaitAsync(op.Token);
                try
                {
                    await Task.Run(() =>
                    {
                        using var fs = new FileStream(entry.Source, FileMode.Open, FileAccess.Read, FileShare.Read, 1 << 16);
                        using var ps = new ProgressStream(fs, op);
                        device.Device.UploadFile(ps, destPath);
                    }, op.Token);
                }
                finally
                {
                    device.Gate.Release();
                }
                existing.Add(finalName);
                op.ItemDone();
                if (relParent is null) result.LocalPaths.Add(destPath);
            }
            catch (OperationCanceledException)
            {
                throw;
            }
            catch (Exception ex)
            {
                result.Errors.Add($"{name}: {ex.Message}");
                if (entry.IsDirectory) skippedDirs.Add(entry.Relative);
                else op.ItemDone();
            }
        }
    }

    private async Task DownloadPlanAsync(TransferOperation op, TransferResult result, List<PlanEntry> plan,
        DeviceEntry device, string localDir, bool askConflicts, bool countItems = true)
    {
        var mapped = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
        var skippedDirs = new List<string>();
        ConflictAnswer? applyAll = null;

        foreach (var entry in plan)
        {
            op.Token.ThrowIfCancellationRequested();
            if (skippedDirs.Any(d => entry.Relative.StartsWith(d + "\\", StringComparison.OrdinalIgnoreCase)))
                continue;

            var name = PathUtil.SafeLocalName(PathUtil.FileName(entry.Relative));
            var relParent = entry.Relative.Contains('\\') ? entry.Relative[..entry.Relative.LastIndexOf('\\')] : null;
            var parentLocal = relParent is null ? localDir : mapped[relParent];
            op.CurrentName = name;

            try
            {
                var target = Path.Combine(parentLocal, name);
                if (entry.IsDirectory)
                {
                    Directory.CreateDirectory(target);
                    mapped[entry.Relative] = target;
                    if (relParent is null) result.LocalPaths.Add(target);
                    continue;
                }

                if (File.Exists(target) || Directory.Exists(target))
                {
                    var answer = !askConflicts
                        ? new ConflictAnswer(ConflictChoice.Replace, true)
                        : applyAll ?? Ask(new ConflictRequest(name, false, Path.GetFileName(parentLocal), 0));
                    if (answer.ApplyToAll) applyAll = answer;
                    switch (answer.Choice)
                    {
                        case ConflictChoice.Skip:
                            result.Skipped++;
                            op.AddBytes(entry.Size);
                            if (countItems) op.ItemDone();
                            continue;
                        case ConflictChoice.KeepBoth:
                            target = Path.Combine(parentLocal,
                                PathUtil.UniqueName(name, n => File.Exists(Path.Combine(parentLocal, n)) || Directory.Exists(Path.Combine(parentLocal, n)), true));
                            break;
                    }
                }

                var partial = target + ".mtpdownload";
                await device.Gate.WaitAsync(op.Token);
                try
                {
                    await Task.Run(() =>
                    {
                        try
                        {
                            using (var fs = new FileStream(partial, FileMode.Create, FileAccess.Write, FileShare.None, 1 << 16))
                            using (var ps = new ProgressStream(fs, op))
                                device.Device.DownloadFile(entry.Source, ps);
                            File.Move(partial, target, overwrite: true);
                        }
                        catch
                        {
                            try { File.Delete(partial); } catch { }
                            throw;
                        }
                    }, op.Token);
                }
                finally
                {
                    device.Gate.Release();
                }

                if (entry.Modified is { } m && m.Year > 1971)
                {
                    try { File.SetLastWriteTime(target, m); } catch { }
                }
                if (countItems) op.ItemDone();
                if (relParent is null) result.LocalPaths.Add(target);
            }
            catch (OperationCanceledException)
            {
                throw;
            }
            catch (Exception ex)
            {
                result.Errors.Add($"{name}: {ex.Message}");
                if (entry.IsDirectory) skippedDirs.Add(entry.Relative);
            }
        }
    }

    private ConflictAnswer Ask(ConflictRequest request)
    {
        var resolver = ConflictResolver;
        if (resolver is null) return new ConflictAnswer(ConflictChoice.KeepBoth, false);
        var dispatcher = Application.Current?.Dispatcher;
        if (dispatcher is null || dispatcher.CheckAccess()) return resolver(request);
        return dispatcher.Invoke(() => resolver(request));
    }
}

internal sealed class NaturalStringComparerAdapter : IComparer<string>
{
    public static readonly NaturalStringComparerAdapter Instance = new();
    public int Compare(string? x, string? y) => Interop.NaturalStringComparer.Instance.Compare(x, y);
}
