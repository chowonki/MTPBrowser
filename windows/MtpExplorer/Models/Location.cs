using System.IO;
using System.Text.Json;
using MtpExplorer.Services;

namespace MtpExplorer.Models;

/// <summary>탐색 위치: 장치 목록(홈) → 기기(저장소 목록) → 폴더.</summary>
public sealed record Location(string? DeviceId, string? Path)
{
    public static readonly Location Home = new(null, null);

    public bool IsHome => DeviceId is null;
    public bool IsDeviceRoot => DeviceId is not null && Path is null;
    public bool IsFolder => DeviceId is not null && Path is not null;

    public static Location Device(string deviceId) => new(deviceId, null);
    public static Location Folder(string deviceId, string path) => new(deviceId, path);

    public Location? Parent()
    {
        if (IsHome) return null;
        if (IsDeviceRoot) return Home;
        var device = DeviceManager.Instance.Find(DeviceId);
        if (device is not null && device.Storages.Any(s => SamePath(s.RootPath, Path!)))
            return Device(DeviceId!);
        var parent = PathUtil.Parent(Path!);
        return parent == PathUtil.Separator.ToString() ? Device(DeviceId!) : Folder(DeviceId!, parent);
    }

    public static bool SamePath(string a, string b)
        => string.Equals(a.TrimEnd(PathUtil.Separator), b.TrimEnd(PathUtil.Separator), StringComparison.OrdinalIgnoreCase);

    public bool Equals(Location? other)
        => other is not null && DeviceId == other.DeviceId
           && (Path is null ? other.Path is null : other.Path is not null && SamePath(Path, other.Path));

    public override int GetHashCode()
        => HashCode.Combine(DeviceId, Path?.TrimEnd(PathUtil.Separator).ToUpperInvariant());
}

public sealed record Breadcrumb(string Title, Location Location, bool IsLast);

public sealed class PinnedFolder
{
    public string DeviceId { get; set; } = "";
    public string Path { get; set; } = "";
    public string Name { get; set; } = "";
}

public enum ViewMode
{
    ExtraLargeIcons,
    LargeIcons,
    MediumIcons,
    SmallIcons,
    List,
    Details,
    Tiles,
}

public enum SortField
{
    Name,
    Modified,
    Type,
    Size,
}

public sealed class AppSettings
{
    public ViewMode ViewMode { get; set; } = ViewMode.Details;
    public SortField SortField { get; set; } = SortField.Name;
    public bool SortDescending { get; set; }
    public bool ShowDetailsPane { get; set; }
    public bool ShowNavigationPane { get; set; } = true;
    public bool ShowExtensions { get; set; } = true;
    public bool ShowHidden { get; set; }
    public bool ConfirmDelete { get; set; } = true;
    public List<PinnedFolder> Pinned { get; set; } = new();
    public double WindowLeft { get; set; } = double.NaN;
    public double WindowTop { get; set; } = double.NaN;
    public double WindowWidth { get; set; } = 1180;
    public double WindowHeight { get; set; } = 720;
    public bool WindowMaximized { get; set; }
    public double NavigationPaneWidth { get; set; } = 240;
    public double DetailsPaneWidth { get; set; } = 300;

    private static string FilePath => System.IO.Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "MTPExplorer", "settings.json");

    public static AppSettings Current { get; private set; } = new();

    public static void Load()
    {
        try
        {
            if (File.Exists(FilePath))
                Current = JsonSerializer.Deserialize<AppSettings>(File.ReadAllText(FilePath)) ?? new AppSettings();
        }
        catch (Exception)
        {
            Current = new AppSettings();
        }
    }

    public static void Save()
    {
        try
        {
            Directory.CreateDirectory(System.IO.Path.GetDirectoryName(FilePath)!);
            File.WriteAllText(FilePath, JsonSerializer.Serialize(Current, new JsonSerializerOptions { WriteIndented = true }));
        }
        catch (Exception)
        {
            // 설정 저장 실패는 앱 동작에 영향 없음
        }
    }
}
