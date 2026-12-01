using System.Collections.ObjectModel;
using System.Windows.Media;
using MtpExplorer.Interop;
using MtpExplorer.Models;
using MtpExplorer.Services;

namespace MtpExplorer.ViewModels;

public enum NavKind
{
    QuickAccess,
    Pinned,
    Devices,
    Device,
    Storage,
    Folder,
    Placeholder,
}

/// <summary>왼쪽 탐색 창 트리의 노드. 폴더는 펼칠 때 하위 폴더를 읽습니다.</summary>
public sealed class NavNode : ObservableObject
{
    private bool _isExpanded;
    private bool _isSelected;
    private bool _loaded;
    private string _title;

    public NavNode(NavKind kind, string title, Location? location)
    {
        Kind = kind;
        _title = title;
        Location = location;
        if (kind is NavKind.Storage or NavKind.Folder)
            Children.Add(new NavNode(NavKind.Placeholder, "", null));
    }

    public NavKind Kind { get; }
    public Location? Location { get; }
    public DeviceEntry? Device { get; init; }
    public StorageEntry? Storage { get; init; }
    public PinnedFolder? Pin { get; init; }

    public string Title { get => _title; set => Set(ref _title, value); }

    public ObservableCollection<NavNode> Children { get; } = new();

    public bool IsHeaderLike => Kind is NavKind.QuickAccess or NavKind.Devices;

    /// <summary>Segoe Fluent Icons 글리프 (아이콘 이미지가 없는 그룹 노드용).</summary>
    public string Glyph => Kind switch
    {
        NavKind.QuickAccess => "", // FavoriteStar
        NavKind.Pinned => "",
        NavKind.Devices => "",     // DeviceLaptopNoPic → 장치
        _ => "",
    };

    public ImageSource? Icon => Kind switch
    {
        NavKind.Device => ShellIcons.Stock(Device?.StockIconId ?? ShellIcons.SIID_DEVICECELLPHONE, IconSize.Small),
        NavKind.Storage => ShellIcons.Stock(Storage?.Removable == true ? ShellIcons.SIID_DRIVEREMOVE : ShellIcons.SIID_DRIVEFIXED, IconSize.Small),
        NavKind.Folder or NavKind.Pinned => ShellIcons.Folder(IconSize.Small),
        _ => null,
    };

    public bool IsExpanded
    {
        get => _isExpanded;
        set
        {
            if (Set(ref _isExpanded, value) && value && !_loaded && Kind is NavKind.Storage or NavKind.Folder)
                _ = LoadChildrenAsync();
        }
    }

    public bool IsSelected { get => _isSelected; set => Set(ref _isSelected, value); }

    public async Task LoadChildrenAsync(bool force = false)
    {
        if (_loaded && !force) return;
        _loaded = true;
        var device = Device ?? DeviceManager.Instance.Find(Location?.DeviceId);
        if (device is null || Location?.Path is null) return;

        List<(string Name, string Path)> folders;
        try
        {
            var path = Location.Path;
            var showHidden = AppSettings.Current.ShowHidden;
            folders = await device.RunAsync(md => md.GetDirectoryInfo(path).EnumerateDirectories()
                .Where(d =>
                {
                    if (showHidden) return true;
                    try { return !d.Attributes.HasFlag(MediaDevices.MediaFileAttributes.Hidden); }
                    catch { return true; }
                })
                .Select(d => (d.Name, d.FullName)).ToList());
        }
        catch (Exception)
        {
            folders = new();
            _loaded = false;
        }

        folders.Sort((a, b) => NaturalStringComparer.Instance.Compare(a.Name, b.Name));
        Children.Clear();
        foreach (var f in folders)
            Children.Add(new NavNode(NavKind.Folder, f.Name, Location.Folder(device.Id, f.Path)) { Device = device });
    }

    public override string ToString() => Title;
}
