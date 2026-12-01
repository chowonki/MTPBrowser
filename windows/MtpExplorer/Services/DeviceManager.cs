using System.Collections.ObjectModel;
using System.IO;
using System.Windows;
using MediaDevices;
using MtpExplorer.ViewModels;

namespace MtpExplorer.Services;

public sealed class StorageEntry : ObservableObject
{
    private long _total;
    private long _free;

    public StorageEntry(DeviceEntry device, string name, string rootPath, bool removable)
    {
        Device = device;
        Name = name;
        RootPath = rootPath;
        Removable = removable;
    }

    public DeviceEntry Device { get; }
    public string Name { get; }
    public string RootPath { get; }
    public bool Removable { get; }

    public long Total { get => _total; set { if (Set(ref _total, value)) Notify(); } }
    public long Free { get => _free; set { if (Set(ref _free, value)) Notify(); } }

    public double UsedFraction => Total <= 0 ? 0 : Math.Clamp((double)(Total - Free) / Total, 0, 1);
    public bool IsAlmostFull => UsedFraction >= 0.9;
    public string UsageText => Total <= 0 ? "" : $"{Format.Size(Free)} 사용 가능/{Format.Size(Total)}";

    private void Notify()
    {
        OnPropertyChanged(nameof(UsedFraction));
        OnPropertyChanged(nameof(IsAlmostFull));
        OnPropertyChanged(nameof(UsageText));
    }
}

public sealed class DeviceEntry : ObservableObject
{
    private string _name;
    private string? _problem;
    private int? _battery;

    public DeviceEntry(string id, MediaDevice device, string name)
    {
        Id = id;
        Device = device;
        _name = name;
    }

    public string Id { get; }
    public MediaDevice Device { get; }
    public DeviceType? Kind { get; set; }
    public string? Manufacturer { get; set; }
    public string? Model { get; set; }
    public bool IsConnected { get; set; }

    public string Name { get => _name; set => Set(ref _name, value); }

    /// <summary>저장소를 볼 수 없을 때 사용자에게 보여 줄 안내(예: 파일 전송 모드 아님).</summary>
    public string? Problem { get => _problem; set => Set(ref _problem, value); }

    public int? Battery { get => _battery; set => Set(ref _battery, value); }

    public ObservableCollection<StorageEntry> Storages { get; } = new();

    public int StockIconId => Kind switch
    {
        DeviceType.Camera => ShellIcons.SIID_DEVICECAMERA,
        DeviceType.Video => ShellIcons.SIID_DEVICEVIDEOCAMERA,
        DeviceType.MediaPlayer or DeviceType.AudioRecorder => ShellIcons.SIID_DEVICEAUDIOPLAYER,
        _ => ShellIcons.SIID_DEVICECELLPHONE,
    };

    /// <summary>MTP는 한 번에 한 명령만 처리하므로 기기 단위로 작업을 줄 세웁니다.</summary>
    public SemaphoreSlim Gate { get; } = new(1, 1);

    public async Task<T> RunAsync<T>(Func<MediaDevice, T> work, CancellationToken token = default)
    {
        await Gate.WaitAsync(token).ConfigureAwait(false);
        try
        {
            return await Task.Run(() => work(Device), token).ConfigureAwait(false);
        }
        finally
        {
            Gate.Release();
        }
    }

    public Task RunAsync(Action<MediaDevice> work, CancellationToken token = default)
        => RunAsync<bool>(d => { work(d); return true; }, token);
}

/// <summary>연결된 MTP/PTP 기기 목록을 관리합니다.</summary>
public sealed class DeviceManager
{
    public static DeviceManager Instance { get; } = new();

    private readonly SemaphoreSlim _refreshGate = new(1, 1);

    public ObservableCollection<DeviceEntry> Devices { get; } = new();

    public event EventHandler<DeviceEntry>? DeviceRemoved;
    public event EventHandler? DevicesChanged;

    public DeviceEntry? Find(string? id) => id is null ? null : Devices.FirstOrDefault(d => d.Id == id);

    public async Task RefreshAsync()
    {
        if (!await _refreshGate.WaitAsync(0)) return;
        try
        {
            List<MediaDevice> found;
            try
            {
                found = await Task.Run(() => (MediaDeviceManager.Instance.GetDevices() ?? Enumerable.Empty<MediaDevice>()).ToList());
            }
            catch (Exception)
            {
                found = new List<MediaDevice>();
            }

            var foundIds = new HashSet<string>(found.Select(d => d.DeviceId));

            // 사라진 기기
            foreach (var gone in Devices.Where(d => !foundIds.Contains(d.Id)).ToList())
            {
                Devices.Remove(gone);
                try { gone.Device.Dispose(); } catch { /* 이미 분리됨 */ }
                DeviceRemoved?.Invoke(this, gone);
            }

            foreach (var md in found)
            {
                var existing = Find(md.DeviceId);
                if (existing is not null)
                {
                    if (!ReferenceEquals(existing.Device, md))
                    {
                        try { md.Dispose(); } catch { }
                    }

                    // 잠금 해제 / ‘파일 전송’ 전환을 기다리는 중이면 다시 확인
                    if (!existing.IsConnected || existing.Storages.Count == 0)
                        await LoadAsync(existing);
                    else
                        await RefreshStorageSpaceAsync(existing);
                    continue;
                }

                var entry = new DeviceEntry(md.DeviceId, md, "휴대폰");
                Devices.Add(entry);
                await LoadAsync(entry);
            }

            DevicesChanged?.Invoke(this, EventArgs.Empty);
        }
        finally
        {
            _refreshGate.Release();
        }
    }

    private static async Task LoadAsync(DeviceEntry entry)
    {
        var result = await entry.RunAsync(md =>
        {
            var info = new LoadResult();
            try
            {
                if (!md.IsConnected) md.Connect();
                info.Connected = true;
            }
            catch (Exception ex)
            {
                info.Error = ex.Message;
                return info;
            }

            info.Name = FirstNonEmpty(Try(() => md.FriendlyName), Try(() => md.Description), Try(() => md.Model), "휴대폰");
            info.Kind = Try(() => md.DeviceType);
            info.Manufacturer = Try(() => md.Manufacturer);
            info.Model = Try(() => md.Model);
            info.Battery = Try(() => md.PowerLevel is { } level ? (int?)level : null);

            try
            {
                foreach (var drive in md.GetDrives())
                {
                    var label = FirstNonEmpty(Try(() => drive.VolumeLabel), Try(() => drive.Name), "저장소");
                    var root = Try(() => drive.RootDirectory?.FullName);
                    if (string.IsNullOrEmpty(root)) continue;
                    info.Drives.Add(new DriveResult(label, root,
                        Try(() => drive.TotalSize), Try(() => drive.AvailableFreeSpace),
                        Try(() => drive.DriveType) == DriveType.Removable));
                }
            }
            catch (Exception ex)
            {
                info.Error = ex.Message;
            }
            return info;
        });

        entry.IsConnected = result.Connected;
        if (result.Name is not null) entry.Name = result.Name;
        entry.Kind = result.Kind;
        entry.Manufacturer = result.Manufacturer;
        entry.Model = result.Model;
        entry.Battery = result.Battery;

        entry.Storages.Clear();
        foreach (var d in result.Drives)
            entry.Storages.Add(new StorageEntry(entry, d.Label, d.Root, d.Removable) { Total = d.Total, Free = d.Free });

        entry.Problem = !result.Connected
            ? "휴대폰에 연결할 수 없어요. 휴대폰 잠금을 풀고 ‘데이터 액세스 허용’을 눌러 주세요."
            : entry.Storages.Count == 0
                ? "저장소가 보이지 않아요. 휴대폰 잠금을 풀고, 알림에서 USB 사용 용도를 ‘파일 전송’으로 바꿔 주세요."
                : null;
    }

    public static async Task RefreshStorageSpaceAsync(DeviceEntry entry)
    {
        try
        {
            var spaces = await entry.RunAsync(md => md.GetDrives()
                .Select(d => (Root: Try(() => d.RootDirectory?.FullName), Total: Try(() => d.TotalSize), Free: Try(() => d.AvailableFreeSpace)))
                .ToList());
            foreach (var s in spaces)
            {
                var storage = entry.Storages.FirstOrDefault(x => x.RootPath == s.Root);
                if (storage is null) continue;
                storage.Total = s.Total;
                storage.Free = s.Free;
            }
        }
        catch (Exception)
        {
            // 공간 정보는 부가 정보라 실패해도 무시
        }
    }

    private static T? Try<T>(Func<T> f)
    {
        try { return f(); } catch { return default; }
    }

    private static string FirstNonEmpty(params string?[] values)
        => values.FirstOrDefault(v => !string.IsNullOrWhiteSpace(v))?.Trim() ?? "";

    private sealed class LoadResult
    {
        public bool Connected;
        public string? Error;
        public string? Name;
        public DeviceType? Kind;
        public string? Manufacturer;
        public string? Model;
        public int? Battery;
        public List<DriveResult> Drives { get; } = new();
    }

    private sealed record DriveResult(string Label, string Root, long Total, long Free, bool Removable);
}
