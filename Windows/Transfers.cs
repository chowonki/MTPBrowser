using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace MTPBrowser;

/// <summary>One copy operation shown in the progress window.</summary>
public sealed class TransferJob
{
    public TransferJob(string verb, string source, string destination)
    {
        Verb = verb;
        Source = source;
        Destination = destination;
    }

    public string Verb { get; }            // "복사" / "이동"
    public string Source { get; }
    public string Destination { get; }
    public readonly CancellationTokenSource Cancel = new();
    public readonly DateTime Started = DateTime.Now;

    private long done, total;
    public long Done => Interlocked.Read(ref done);
    public long Total { get => Interlocked.Read(ref total); set => Interlocked.Exchange(ref total, value); }
    public void Add(long n) => Interlocked.Add(ref done, n);

    public int FilesTotal { get; set; }
    public int FilesDone { get; set; }
    public volatile string Current = "";
    public bool Measuring { get; set; } = true;
    public bool Finished { get; set; }

    public double Fraction => Total > 0 ? Math.Min(1, (double)Done / Total) : 0;
}

/// <summary>Counts bytes going through a stream and aborts when the job is cancelled.</summary>
public sealed class ProgressStream : Stream
{
    private readonly Stream inner;
    private readonly TransferJob job;

    public ProgressStream(Stream inner, TransferJob job) { this.inner = inner; this.job = job; }

    public override bool CanRead => inner.CanRead;
    public override bool CanSeek => inner.CanSeek;
    public override bool CanWrite => inner.CanWrite;
    public override long Length => inner.Length;
    public override long Position { get => inner.Position; set => inner.Position = value; }
    public override void Flush() => inner.Flush();
    public override long Seek(long offset, SeekOrigin origin) => inner.Seek(offset, origin);
    public override void SetLength(long value) => inner.SetLength(value);

    public override int Read(byte[] buffer, int offset, int count)
    {
        job.Cancel.Token.ThrowIfCancellationRequested();
        int n = inner.Read(buffer, offset, count);
        job.Add(n);
        return n;
    }

    public override void Write(byte[] buffer, int offset, int count)
    {
        job.Cancel.Token.ThrowIfCancellationRequested();
        inner.Write(buffer, offset, count);
        job.Add(count);
    }

    protected override void Dispose(bool disposing)
    {
        if (disposing) inner.Dispose();
        base.Dispose(disposing);
    }
}

public enum ConflictChoice { Replace, KeepBoth, Skip }

/// <summary>Windows 11 "파일 바꾸기 또는 건너뛰기" prompt, remembering "apply to all".</summary>
public sealed class ConflictResolver
{
    private ConflictChoice? remembered;
    private static readonly SemaphoreSlim dialogGate = new(1, 1);

    public async Task<ConflictChoice> ResolveAsync(string name, string destination)
    {
        if (remembered is ConflictChoice r) return r;
        await dialogGate.WaitAsync();
        try
        {
            var applyAll = new CheckBox { Content = "모든 충돌에 적용", Margin = new Thickness(0, 12, 0, 0) };
            var panel = new StackPanel();
            panel.Children.Add(new TextBlock
            {
                Text = $"대상 위치 “{destination}”에 이름이 “{name}”인 파일이 이미 있습니다.",
                TextWrapping = TextWrapping.Wrap,
            });
            panel.Children.Add(applyAll);
            var dialog = new ContentDialog
            {
                Title = "파일 바꾸기 또는 건너뛰기",
                Content = panel,
                PrimaryButtonText = "파일 바꾸기",
                SecondaryButtonText = "둘 다 유지",
                CloseButtonText = "이 파일 건너뛰기",
                DefaultButton = ContentDialogButton.Primary,
                XamlRoot = App.Main!.Content.XamlRoot,
            };
            var result = await dialog.ShowAsync();
            var choice = result switch
            {
                ContentDialogResult.Primary => ConflictChoice.Replace,
                ContentDialogResult.Secondary => ConflictChoice.KeepBoth,
                _ => ConflictChoice.Skip,
            };
            if (applyAll.IsChecked == true) remembered = choice;
            return choice;
        }
        finally { dialogGate.Release(); }
    }

    public static string UniqueName(string name, ICollection<string> existingLower)
    {
        if (!existingLower.Contains(name.ToLowerInvariant())) return name;
        string stem = Path.GetFileNameWithoutExtension(name), ext = Path.GetExtension(name);
        for (int i = 2; ; i++)
        {
            string candidate = $"{stem} ({i}){ext}";
            if (!existingLower.Contains(candidate.ToLowerInvariant())) return candidate;
        }
    }
}

/// <summary>Recursive copy operations between the phone and this PC.</summary>
public static class FileOps
{
    private static DeviceService Dev => DeviceService.Shared;

    public static string TempRoot
    {
        get
        {
            string p = Path.Combine(Path.GetTempPath(), "MTPBrowser");
            Directory.CreateDirectory(p);
            return p;
        }
    }

    public static string NewTempFolder()
    {
        string p = Path.Combine(TempRoot, Guid.NewGuid().ToString("N")[..12]);
        Directory.CreateDirectory(p);
        return p;
    }

    /// <summary>Counts bytes and files below device items (folders are walked).</summary>
    public static async Task MeasureAsync(IEnumerable<FileItem> items, TransferJob job)
    {
        long bytes = 0; int files = 0;
        async Task Walk(string device, string path)
        {
            foreach (var e in await Dev.ListAsync(device, path))
            {
                job.Cancel.Token.ThrowIfCancellationRequested();
                if (e.IsFolder) await Walk(device, e.Path);
                else { bytes += (long)e.Size; files++; }
            }
        }
        foreach (var i in items)
        {
            if (i.IsFolder) await Walk(i.DeviceId, i.Path);
            else { bytes += (long)i.Size; files++; }
        }
        job.Total += bytes;
        job.FilesTotal += files;
    }

    public static void MeasureLocal(IEnumerable<string> paths, TransferJob job)
    {
        long bytes = 0; int files = 0;
        foreach (var p in paths)
        {
            if (Directory.Exists(p))
            {
                foreach (var f in Directory.EnumerateFiles(p, "*", SearchOption.AllDirectories))
                {
                    try { bytes += new FileInfo(f).Length; files++; } catch { }
                }
            }
            else if (File.Exists(p)) { bytes += new FileInfo(p).Length; files++; }
        }
        job.Total += bytes;
        job.FilesTotal += files;
    }

    /// <summary>Phone → PC. Returns the local paths of the top-level items.</summary>
    public static async Task<List<string>> DownloadAsync(IEnumerable<FileItem> items, string folder,
        TransferJob job, ConflictResolver? resolver)
    {
        var results = new List<string>();
        foreach (var item in items)
        {
            job.Cancel.Token.ThrowIfCancellationRequested();
            string target = Path.Combine(folder, item.Name);
            if ((File.Exists(target) || Directory.Exists(target)) && resolver is not null && !item.IsFolder)
            {
                switch (await resolver.ResolveAsync(item.Name, Path.GetFileName(folder.TrimEnd('\\'))))
                {
                    case ConflictChoice.Skip:
                        job.Add((long)item.Size); job.FilesDone++;
                        continue;
                    case ConflictChoice.KeepBoth:
                        var existing = Directory.EnumerateFileSystemEntries(folder)
                            .Select(p => Path.GetFileName(p).ToLowerInvariant()).ToHashSet();
                        target = Path.Combine(folder, ConflictResolver.UniqueName(item.Name, existing));
                        break;
                }
            }
            if (item.IsFolder)
            {
                Directory.CreateDirectory(target);
                var kids = (await Dev.ListAsync(item.DeviceId, item.Path))
                    .Select(e => new FileItem(item.DeviceId, e.Name, e.Path, e.IsFolder ? ItemKind.Folder : ItemKind.File, e.Size, e.Modified));
                await DownloadAsync(kids.ToList(), target, job, resolver);
            }
            else
            {
                job.Current = item.Name;
                string partial = target + ".mtpdownload";
                try
                {
                    using (var fs = new FileStream(partial, FileMode.Create, FileAccess.Write, FileShare.None, 1 << 20))
                    using (var ps = new ProgressStream(fs, job))
                        await Dev.DownloadAsync(item.DeviceId, item.Path, ps);
                    File.Move(partial, target, overwrite: true);
                    if (item.Modified is DateTime m && m.Year > 1971)
                        try { File.SetLastWriteTime(target, m); } catch { }
                }
                catch
                {
                    try { File.Delete(partial); } catch { }
                    throw;
                }
                job.FilesDone++;
            }
            results.Add(target);
        }
        return results;
    }

    /// <summary>PC → phone, into the device folder <paramref name="parent"/>.</summary>
    public static async Task UploadAsync(IEnumerable<string> paths, string device, string parent,
        TransferJob job, ConflictResolver resolver)
    {
        var existing = await Dev.ListAsync(device, parent);
        var names = existing.Select(e => e.Name.ToLowerInvariant()).ToHashSet();
        foreach (var local in paths)
        {
            job.Cancel.Token.ThrowIfCancellationRequested();
            string name = Path.GetFileName(local.TrimEnd('\\'));
            bool isDir = Directory.Exists(local);
            if (!isDir && !File.Exists(local)) continue;
            var dup = existing.FirstOrDefault(e => string.Equals(e.Name, name, StringComparison.OrdinalIgnoreCase));
            if (dup is not null)
            {
                if (isDir && dup.IsFolder)
                {
                    // Merge into the existing folder, like Explorer.
                    await UploadAsync(Directory.EnumerateFileSystemEntries(local).ToList(), device, dup.Path, job, resolver);
                    continue;
                }
                switch (await resolver.ResolveAsync(name, Path.GetFileName(parent.TrimEnd('\\'))))
                {
                    case ConflictChoice.Skip:
                        if (!isDir) { job.Add(new FileInfo(local).Length); job.FilesDone++; }
                        continue;
                    case ConflictChoice.KeepBoth:
                        name = ConflictResolver.UniqueName(name, names);
                        break;
                    case ConflictChoice.Replace:
                        await Dev.DeleteAsync(device, dup.Path, dup.IsFolder);
                        break;
                }
            }
            names.Add(name.ToLowerInvariant());
            string target = DeviceService.Join(parent, name);
            if (isDir)
            {
                await Dev.CreateFolderAsync(device, target);
                await UploadAsync(Directory.EnumerateFileSystemEntries(local).ToList(), device, target, job, resolver);
            }
            else
            {
                job.Current = name;
                using (var fs = new FileStream(local, FileMode.Open, FileAccess.Read, FileShare.Read, 1 << 20))
                using (var ps = new ProgressStream(fs, job))
                    await Dev.UploadAsync(device, ps, target);
                job.FilesDone++;
            }
        }
    }
}
