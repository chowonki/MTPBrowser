using System.Collections.Concurrent;
using MediaDevices;

namespace MTPBrowser;

public sealed record StorageInfo(string Name, string Path);
public sealed record DeviceInfo(string Id, string Name, IReadOnlyList<StorageInfo> Storages, string? Error);
public sealed record EntryInfo(string Name, string Path, bool IsFolder, ulong Size, DateTime? Modified);

/// <summary>
/// All Windows Portable Devices (WPD) calls run on one dedicated worker thread, one at a time,
/// so the UI never blocks and the device never sees overlapping requests.
/// </summary>
public sealed class DeviceService
{
    public static DeviceService Shared { get; } = new();

    private readonly BlockingCollection<Action> queue = new();
    private readonly Dictionary<string, MediaDevice> devices = new();
    private readonly Dictionary<string, DeviceInfo> infos = new();

    private DeviceService()
    {
        var thread = new Thread(() =>
        {
            foreach (var work in queue.GetConsumingEnumerable()) work();
        })
        { IsBackground = true, Name = "WPD worker" };
        thread.SetApartmentState(ApartmentState.MTA);
        thread.Start();
    }

    public Task<T> Run<T>(Func<T> func)
    {
        var tcs = new TaskCompletionSource<T>(TaskCreationOptions.RunContinuationsAsynchronously);
        queue.Add(() =>
        {
            try { tcs.SetResult(func()); }
            catch (Exception e) { tcs.SetException(e); }
        });
        return tcs.Task;
    }

    public Task Run(Action action) => Run(() => { action(); return true; });

    private MediaDevice Get(string id) =>
        devices.TryGetValue(id, out var d) ? d : throw new InvalidOperationException("기기 연결이 끊겼습니다.");

    private static string DisplayName(MediaDevice d)
    {
        foreach (var s in new[] { Safe(() => d.FriendlyName), Safe(() => d.Description), Safe(() => d.Model) })
            if (!string.IsNullOrWhiteSpace(s)) return s!;
        return "휴대 기기";
    }

    private static string? Safe(Func<string?> f)
    {
        try { return f(); } catch { return null; }
    }

    /// <summary>Finds connected devices, connecting new ones and dropping vanished ones.</summary>
    public Task<List<DeviceInfo>> ScanAsync() => Run(() =>
    {
        var seen = new HashSet<string>();
        var result = new List<DeviceInfo>();
        foreach (var d in MediaDevice.GetDevices())
        {
            string id = d.DeviceId;
            seen.Add(id);
            if (devices.ContainsKey(id))
            {
                d.Dispose();
                result.Add(infos[id]);
                continue;
            }
            try
            {
                d.Connect();
                var storages = new List<StorageInfo>();
                foreach (var s in d.GetDirectoryInfo(@"\").EnumerateDirectories())
                    storages.Add(new StorageInfo(s.Name, s.FullName));
                devices[id] = d;
                var info = new DeviceInfo(id, DisplayName(d), storages, storages.Count == 0
                    ? "휴대폰 잠금을 풀고 USB 용도를 ‘파일 전송’으로 바꿔 주세요." : null);
                if (storages.Count == 0)
                {
                    // Locked phones expose no storage yet: retry on the next scan.
                    try { d.Disconnect(); } catch { }
                    d.Dispose();
                    devices.Remove(id);
                }
                else infos[id] = info;
                Log.Write($"device: {info.Name} storages={storages.Count}");
                result.Add(info);
            }
            catch (Exception e)
            {
                Log.Write($"device connect failed: {e.Message}");
                result.Add(new DeviceInfo(id, DisplayName(d), Array.Empty<StorageInfo>(), e.Message));
                d.Dispose();
            }
        }
        foreach (var gone in devices.Keys.Where(k => !seen.Contains(k)).ToList())
        {
            try { devices[gone].Disconnect(); devices[gone].Dispose(); } catch { }
            devices.Remove(gone);
            infos.Remove(gone);
        }
        return result;
    });

    public Task<List<EntryInfo>> ListAsync(string id, string path) => Run(() =>
    {
        var dir = Get(id).GetDirectoryInfo(path);
        var list = new List<EntryInfo>();
        foreach (var info in dir.EnumerateFileSystemInfos())
        {
            bool isDir = info is MediaDirectoryInfo;
            DateTime? modified = info.LastWriteTime;
            list.Add(new EntryInfo(info.Name, info.FullName, isDir, isDir ? 0 : (ulong)info.Length, modified));
        }
        return list;
    });

    public Task DownloadAsync(string id, string path, Stream target) => Run(() => Get(id).DownloadFile(path, target));

    public Task UploadAsync(string id, Stream source, string path) => Run(() => Get(id).UploadFile(source, path));

    public Task CreateFolderAsync(string id, string path) => Run(() => Get(id).CreateDirectory(path));

    public Task DeleteAsync(string id, string path, bool isFolder) => Run(() =>
    {
        var d = Get(id);
        if (isFolder) d.DeleteDirectory(path, true); else d.DeleteFile(path);
    });

    public Task RenameAsync(string id, string path, string newName) => Run(() => Get(id).Rename(path, newName));

    public Task<byte[]?> ThumbnailAsync(string id, string path) => Run<byte[]?>(() =>
    {
        try
        {
            using var ms = new MemoryStream();
            Get(id).DownloadThumbnail(path, ms);
            return ms.Length > 0 ? ms.ToArray() : null;
        }
        catch { return null; }
    });

    public static string Join(string parent, string name) => parent.TrimEnd('\\') + "\\" + name;

    public static string Parent(string path)
    {
        int i = path.TrimEnd('\\').LastIndexOf('\\');
        return i <= 0 ? "\\" : path[..i];
    }
}
