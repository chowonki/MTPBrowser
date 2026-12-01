using System.Collections.ObjectModel;
using System.Collections.Specialized;
using MtpExplorer.Models;
using MtpExplorer.Services;

namespace MtpExplorer.ViewModels;

/// <summary>앱 안 클립보드: 휴대폰 항목을 복사/잘라내기 했을 때.</summary>
public sealed record DeviceClipboard(DeviceEntry Device, IReadOnlyList<FileItem> Items, bool Cut);

public sealed class MainViewModel : ObservableObject
{
    private BrowserTab? _selectedTab;
    private DeviceClipboard? _clipboard;
    private double _tabWidth = 220;

    public MainViewModel()
    {
        QuickAccess = new NavNode(NavKind.QuickAccess, "빠른 액세스", null) { IsExpanded = true };
        DevicesNode = new NavNode(NavKind.Devices, "장치", Location.Home) { IsExpanded = true };
        NavRoots = new ObservableCollection<NavNode> { QuickAccess, DevicesNode };

        DeviceManager.Instance.DevicesChanged += (_, _) => RebuildNavigation();
        DeviceManager.Instance.Devices.CollectionChanged += (_, _) => RebuildNavigation();
        RebuildPinned();
    }

    public ObservableCollection<BrowserTab> Tabs { get; } = new();

    public BrowserTab? SelectedTab
    {
        get => _selectedTab;
        set => Set(ref _selectedTab, value);
    }

    /// <summary>탭이 많아지면 탐색기처럼 좁아집니다.</summary>
    public double TabWidth { get => _tabWidth; set => Set(ref _tabWidth, value); }

    public ObservableCollection<NavNode> NavRoots { get; }
    public NavNode QuickAccess { get; }
    public NavNode DevicesNode { get; }

    public DeviceClipboard? Clipboard
    {
        get => _clipboard;
        set
        {
            if (_clipboard is not null)
                foreach (var item in _clipboard.Items) item.IsCut = false;
            _clipboard = value;
            if (value is { Cut: true })
                foreach (var item in value.Items) item.IsCut = true;
            OnPropertyChanged();
        }
    }

    public BrowserTab NewTab(Location? location = null, int? index = null)
    {
        var tab = new BrowserTab();
        if (index is { } i && i >= 0 && i <= Tabs.Count) Tabs.Insert(i, tab);
        else Tabs.Add(tab);
        SelectedTab = tab;
        _ = tab.NavigateAsync(location ?? Location.Home, addToHistory: false);
        return tab;
    }

    public void CloseTab(BrowserTab tab)
    {
        var index = Tabs.IndexOf(tab);
        if (index < 0) return;
        Tabs.RemoveAt(index);
        if (Tabs.Count == 0) return;
        if (SelectedTab == tab || SelectedTab is null)
            SelectedTab = Tabs[Math.Min(index, Tabs.Count - 1)];
    }

    // ── 탐색 창 ───────────────────────────────────────────────

    public void RebuildNavigation()
    {
        var devices = DeviceManager.Instance.Devices;

        // 기존 노드를 최대한 유지해서 펼침 상태를 잃지 않게
        foreach (var node in DevicesNode.Children.Where(n => devices.All(d => d.Id != n.Device?.Id)).ToList())
            DevicesNode.Children.Remove(node);

        foreach (var device in devices)
        {
            var node = DevicesNode.Children.FirstOrDefault(n => n.Device?.Id == device.Id);
            if (node is null)
            {
                node = new NavNode(NavKind.Device, device.Name, Location.Device(device.Id)) { Device = device, IsExpanded = true };
                DevicesNode.Children.Add(node);
                device.Storages.CollectionChanged += (_, _) => SyncStorages(node, device);
            }
            node.Title = device.Name;
            SyncStorages(node, device);
        }

        RebuildPinned();
    }

    private static void SyncStorages(NavNode deviceNode, DeviceEntry device)
    {
        foreach (var n in deviceNode.Children.Where(n => device.Storages.All(s => s.RootPath != n.Storage?.RootPath)).ToList())
            deviceNode.Children.Remove(n);
        foreach (var storage in device.Storages)
        {
            if (deviceNode.Children.Any(n => n.Storage?.RootPath == storage.RootPath)) continue;
            deviceNode.Children.Add(new NavNode(NavKind.Storage, storage.Name, Location.Folder(device.Id, storage.RootPath))
            {
                Device = device,
                Storage = storage,
            });
        }
    }

    public void RebuildPinned()
    {
        QuickAccess.Children.Clear();
        foreach (var pin in AppSettings.Current.Pinned)
        {
            var connected = DeviceManager.Instance.Find(pin.DeviceId) is not null;
            QuickAccess.Children.Add(new NavNode(NavKind.Pinned, connected ? pin.Name : $"{pin.Name} (연결 안 됨)",
                Location.Folder(pin.DeviceId, pin.Path)) { Pin = pin });
        }
    }

    public bool IsPinned(Location location)
        => location.IsFolder && AppSettings.Current.Pinned.Any(p => p.DeviceId == location.DeviceId && Location.SamePath(p.Path, location.Path!));

    public void Pin(Location location, string name)
    {
        if (!location.IsFolder || IsPinned(location)) return;
        AppSettings.Current.Pinned.Add(new PinnedFolder { DeviceId = location.DeviceId!, Path = location.Path!, Name = name });
        AppSettings.Save();
        RebuildPinned();
    }

    public void Unpin(Location location)
    {
        AppSettings.Current.Pinned.RemoveAll(p => p.DeviceId == location.DeviceId && Location.SamePath(p.Path, location.Path ?? ""));
        AppSettings.Save();
        RebuildPinned();
    }
}
