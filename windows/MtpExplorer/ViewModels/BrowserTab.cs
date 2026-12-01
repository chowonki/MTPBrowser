using System.Collections.ObjectModel;
using System.Windows.Media;
using MtpExplorer.Interop;
using MtpExplorer.Models;
using MtpExplorer.Services;

namespace MtpExplorer.ViewModels;

/// <summary>탐색기 탭 하나: 현재 위치, 방문 기록, 항목 목록, 선택, 검색.</summary>
public sealed class BrowserTab : ObservableObject
{
    private readonly Stack<Location> _back = new();
    private readonly Stack<Location> _forward = new();
    private List<FileItem> _all = new();
    private Location _location = Location.Home;
    private ObservableCollection<FileItem> _items = new();
    private bool _isLoading;
    private string? _error;
    private string _searchText = "";
    private int _generation;
    private int _selectedCount;
    private long _selectedSize;
    private FileItem? _focusedItem;

    public BrowserTab()
    {
        Breadcrumbs = new ObservableCollection<Breadcrumb>();
    }

    public Location Location
    {
        get => _location;
        private set
        {
            if (Set(ref _location, value))
            {
                OnPropertyChanged(nameof(Title));
                OnPropertyChanged(nameof(TabIcon));
                OnPropertyChanged(nameof(IsFolder));
                OnPropertyChanged(nameof(IsHome));
                OnPropertyChanged(nameof(EffectiveViewMode));
                OnPropertyChanged(nameof(SearchPlaceholder));
                OnPropertyChanged(nameof(AddressText));
            }
        }
    }

    public bool IsHome => Location.IsHome;
    public bool IsFolder => Location.IsFolder;

    public ObservableCollection<FileItem> Items { get => _items; private set => Set(ref _items, value); }
    public ObservableCollection<Breadcrumb> Breadcrumbs { get; }

    public bool IsLoading { get => _isLoading; private set => Set(ref _isLoading, value); }

    /// <summary>목록 위 알림 표시줄(InfoBar)에 보일 오류/안내.</summary>
    public string? Error
    {
        get => _error;
        set
        {
            if (Set(ref _error, value)) OnPropertyChanged(nameof(HasError));
        }
    }

    public bool HasError => !string.IsNullOrEmpty(_error);

    public bool CanGoBack => _back.Count > 0;
    public bool CanGoForward => _forward.Count > 0;
    public bool CanGoUp => !Location.IsHome;

    public IEnumerable<Location> BackHistory => _back;
    public IEnumerable<Location> ForwardHistory => _forward;

    public string Title => TitleFor(Location);

    public ImageSource? TabIcon => IconFor(Location, IconSize.Small);

    public string AddressText => string.Join(" › ", Breadcrumbs.Select(b => b.Title));

    public string SearchPlaceholder => $"{Title} 검색";

    // ── 보기 / 정렬 ─────────────────────────────────────────

    public ViewMode ViewMode
    {
        get => AppSettings.Current.ViewMode;
        set
        {
            if (AppSettings.Current.ViewMode == value) return;
            AppSettings.Current.ViewMode = value;
            OnPropertyChanged();
            OnPropertyChanged(nameof(EffectiveViewMode));
        }
    }

    /// <summary>장치·저장소 목록은 탐색기의 ‘내 PC’처럼 항상 타일로 보여 줍니다.</summary>
    public ViewMode EffectiveViewMode => Location.IsFolder ? ViewMode : ViewMode.Tiles;

    public SortField SortField => AppSettings.Current.SortField;
    public bool SortDescending => AppSettings.Current.SortDescending;

    public void SetSort(SortField field, bool? descending = null)
    {
        var s = AppSettings.Current;
        if (descending is null && s.SortField == field) s.SortDescending = !s.SortDescending;
        else if (descending is not null) s.SortDescending = descending.Value;
        else s.SortDescending = field is SortField.Modified or SortField.Size;
        s.SortField = field;
        OnPropertyChanged(nameof(SortField));
        OnPropertyChanged(nameof(SortDescending));
        ApplyFilterAndSort();
    }

    // ── 검색 ─────────────────────────────────────────────────

    public string SearchText
    {
        get => _searchText;
        set
        {
            if (Set(ref _searchText, value ?? "")) ApplyFilterAndSort();
        }
    }

    public bool IsSearching => !string.IsNullOrWhiteSpace(_searchText);

    // ── 선택 / 상태 표시줄 ─────────────────────────────────────

    public IReadOnlyList<FileItem> SelectedItems { get; private set; } = Array.Empty<FileItem>();

    public FileItem? FocusedItem { get => _focusedItem; private set => Set(ref _focusedItem, value); }

    public void UpdateSelection(IReadOnlyList<FileItem> selected)
    {
        SelectedItems = selected;
        _selectedCount = selected.Count;
        _selectedSize = selected.Where(i => i.IsFile).Sum(i => (long)i.Size);
        FocusedItem = selected.Count == 1 ? selected[0] : null;
        OnPropertyChanged(nameof(SelectedItems));
        OnPropertyChanged(nameof(SelectionText));
        OnPropertyChanged(nameof(HasSelection));
    }

    public bool HasSelection => _selectedCount > 0;

    public string ItemCountText => IsLoading && Items.Count == 0 ? "작업 중..." : $"{Items.Count}개 항목";

    public string SelectionText
    {
        get
        {
            if (_selectedCount == 0) return "";
            var text = $"{_selectedCount}개 항목 선택함";
            if (SelectedItems.Any(i => i.IsFile) && !SelectedItems.Any(i => i.IsContainer))
                text += $"  {Format.Size(_selectedSize)}";
            return text;
        }
    }

    // ── 탐색 ─────────────────────────────────────────────────

    public event EventHandler? Navigated;

    public Task NavigateAsync(Location location, bool addToHistory = true)
    {
        if (addToHistory && !location.Equals(Location))
        {
            _back.Push(Location);
            _forward.Clear();
        }
        Location = location;
        _searchText = "";
        OnPropertyChanged(nameof(SearchText));
        NotifyHistory();
        return LoadAsync();
    }

    public Task GoBackAsync()
    {
        if (_back.Count == 0) return Task.CompletedTask;
        _forward.Push(Location);
        Location = _back.Pop();
        NotifyHistory();
        return LoadAsync();
    }

    public Task GoForwardAsync()
    {
        if (_forward.Count == 0) return Task.CompletedTask;
        _back.Push(Location);
        Location = _forward.Pop();
        NotifyHistory();
        return LoadAsync();
    }

    /// <summary>기록 목록에서 고른 곳으로 여러 단계 이동.</summary>
    public Task GoToHistoryAsync(Location target, bool back)
    {
        var from = back ? _back : _forward;
        var to = back ? _forward : _back;
        if (!from.Contains(target)) return Task.CompletedTask;
        to.Push(Location);
        while (from.Count > 0)
        {
            var next = from.Pop();
            if (next.Equals(target))
            {
                Location = next;
                break;
            }
            to.Push(next);
        }
        NotifyHistory();
        return LoadAsync();
    }

    public Task GoUpAsync()
    {
        var parent = Location.Parent();
        return parent is null ? Task.CompletedTask : NavigateAsync(parent);
    }

    public Task RefreshAsync() => LoadAsync(keepSelection: true);

    private void NotifyHistory()
    {
        OnPropertyChanged(nameof(CanGoBack));
        OnPropertyChanged(nameof(CanGoForward));
        OnPropertyChanged(nameof(CanGoUp));
        OnPropertyChanged(nameof(BackHistory));
        OnPropertyChanged(nameof(ForwardHistory));
    }

    /// <summary>폴더를 다시 읽은 뒤 이 이름의 항목을 선택하라는 요청 (새 폴더, 붙여넣기 후).</summary>
    public string? PendingSelectName { get; set; }
    public bool PendingRename { get; set; }

    private async Task LoadAsync(bool keepSelection = false)
    {
        var generation = ++_generation;
        var location = Location;
        var previouslySelected = keepSelection ? SelectedItems.Select(i => i.Name).ToHashSet() : null;

        ThumbnailLoader.Instance.Clear();
        RebuildBreadcrumbs();
        IsLoading = true;
        if (!keepSelection) Error = null;
        if (!keepSelection)
        {
            _all = new List<FileItem>();
            Items = new ObservableCollection<FileItem>();
            UpdateSelection(Array.Empty<FileItem>());
        }
        OnPropertyChanged(nameof(ItemCountText));

        List<FileItem> loaded;
        try
        {
            loaded = await ReadAsync(location);
        }
        catch (Exception ex)
        {
            if (generation != _generation) return;
            IsLoading = false;
            _all = new List<FileItem>();
            Items = new ObservableCollection<FileItem>();
            Error = DescribeError(ex);
            OnPropertyChanged(nameof(ItemCountText));
            return;
        }

        if (generation != _generation) return;

        if (previouslySelected is not null)
        {
            // 새로 고침 뒤에도 같은 이름은 계속 선택된 것으로 표시
            foreach (var item in loaded) item.IsSelectedHint = previouslySelected.Contains(item.Name);
        }

        _all = loaded;
        IsLoading = false;
        ApplyFilterAndSort();
        Error = location.IsDeviceRoot ? DeviceManager.Instance.Find(location.DeviceId)?.Problem : null;
        Navigated?.Invoke(this, EventArgs.Empty);
    }

    private static async Task<List<FileItem>> ReadAsync(Location location)
    {
        if (location.IsHome)
        {
            return DeviceManager.Instance.Devices
                .Select(d => new FileItem(ItemKind.Device, d.Name, d.Id, null) { Device = d })
                .ToList();
        }

        var device = DeviceManager.Instance.Find(location.DeviceId)
                     ?? throw new InvalidOperationException("기기가 연결되어 있지 않습니다. USB 케이블과 휴대폰 화면을 확인하세요.");

        if (location.IsDeviceRoot)
        {
            _ = DeviceManager.RefreshStorageSpaceAsync(device);
            return device.Storages
                .Select(s => new FileItem(ItemKind.Storage, s.Name, device.Id, s.RootPath) { Device = device, Storage = s })
                .ToList();
        }

        var showHidden = AppSettings.Current.ShowHidden;
        // MTP 속성 읽기가 UI를 멈추지 않도록 항목 만들기까지 백그라운드에서
        return await device.RunAsync(md =>
        {
            var infos = md.GetDirectoryInfo(location.Path!).EnumerateFileSystemInfos().ToList();
            var result = new List<FileItem>(infos.Count);
            foreach (var info in infos)
            {
                MediaDevices.MediaFileAttributes attrs;
                try { attrs = info.Attributes; } catch { attrs = MediaDevices.MediaFileAttributes.Normal; }
                if (!showHidden && (attrs.HasFlag(MediaDevices.MediaFileAttributes.Hidden) || attrs.HasFlag(MediaDevices.MediaFileAttributes.System)))
                    continue;

                var isDir = TransferEngine.IsDirectory(info);
                result.Add(new FileItem(isDir ? ItemKind.Folder : ItemKind.File, info.Name, device.Id, info.FullName)
                {
                    Info = info,
                    Device = device,
                    Size = isDir ? 0 : SafeLength(info),
                    Modified = SafeDate(() => info.LastWriteTime) ?? SafeDate(() => info.DateAuthored),
                    Created = SafeDate(() => info.CreationTime),
                });
            }
            return result;
        });
    }

    private static ulong SafeLength(MediaDevices.MediaFileSystemInfo info)
    {
        try { return info.Length; } catch { return 0; }
    }

    private static DateTime? SafeDate(Func<DateTime?> f)
    {
        try { return f(); } catch { return null; }
    }

    public static string DescribeError(Exception ex) => ex switch
    {
        System.Runtime.InteropServices.COMException com when (uint)com.HResult == 0x80070005
            => "휴대폰이 접근을 허용하지 않았습니다. 휴대폰 잠금을 풀고 ‘데이터 액세스 허용’을 눌러 주세요.",
        System.Runtime.InteropServices.COMException com when (uint)com.HResult == 0x8007048F || (uint)com.HResult == 0x80070015
            => "기기가 분리되었거나 응답하지 않습니다. 케이블을 확인하세요.",
        System.IO.DirectoryNotFoundException or System.IO.FileNotFoundException
            => "이 위치를 찾을 수 없습니다. 이동되었거나 삭제되었을 수 있습니다.",
        _ => ex.Message,
    };

    /// <summary>현재 목록에서 항목을 빼거나 넣고 정렬을 다시 합니다 (다시 읽지 않고).</summary>
    public void ReplaceItems(IEnumerable<FileItem> remove, IEnumerable<FileItem> add)
    {
        var removeSet = remove.ToHashSet();
        _all = _all.Where(i => !removeSet.Contains(i)).Concat(add).ToList();
        ApplyFilterAndSort();
    }

    public IReadOnlyList<FileItem> AllItems => _all;

    public void ApplyFilterAndSort()
    {
        IEnumerable<FileItem> query = _all;
        if (IsSearching)
        {
            var term = _searchText.Trim();
            query = query.Where(i => i.Name.Contains(term, StringComparison.CurrentCultureIgnoreCase));
        }

        var list = query.ToList();
        if (Location.IsFolder) list.Sort(CompareItems);
        // 목록을 새로 만들면 화면의 선택이 풀리므로, 다시 선택할 수 있게 표시해 둡니다.
        foreach (var item in SelectedItems) item.IsSelectedHint = true;
        Items = new ObservableCollection<FileItem>(list);
        OnPropertyChanged(nameof(ItemCountText));
        OnPropertyChanged(nameof(IsSearching));
    }

    private int CompareItems(FileItem a, FileItem b)
    {
        // 폴더가 항상 먼저 (탐색기 기본)
        if (a.IsContainer != b.IsContainer) return a.IsContainer ? -1 : 1;
        var s = AppSettings.Current;
        var c = s.SortField switch
        {
            SortField.Modified => Nullable.Compare(a.Modified, b.Modified),
            SortField.Size => a.Size.CompareTo(b.Size),
            SortField.Type => string.Compare(a.TypeName, b.TypeName, StringComparison.CurrentCultureIgnoreCase),
            _ => 0,
        };
        if (c == 0) c = NaturalStringComparer.Instance.Compare(a.Name, b.Name);
        return s.SortDescending ? -c : c;
    }

    // ── 주소 표시줄 ───────────────────────────────────────────

    private void RebuildBreadcrumbs()
    {
        Breadcrumbs.Clear();
        var parts = new List<(string, Location)> { ("장치", Location.Home) };
        if (!Location.IsHome)
        {
            var device = DeviceManager.Instance.Find(Location.DeviceId);
            parts.Add((device?.Name ?? "기기", Location.Device(Location.DeviceId!)));
            if (Location.Path is { } path && device is not null)
            {
                var storage = device.Storages.FirstOrDefault(s => PathUtil.IsSameOrInside(path, s.RootPath));
                string current;
                string rest;
                if (storage is not null)
                {
                    current = storage.RootPath.TrimEnd(PathUtil.Separator);
                    parts.Add((storage.Name, Location.Folder(device.Id, current)));
                    rest = path.TrimEnd(PathUtil.Separator).Length > current.Length
                        ? path.TrimEnd(PathUtil.Separator)[(current.Length + 1)..]
                        : "";
                }
                else
                {
                    current = "";
                    rest = path.Trim(PathUtil.Separator);
                }

                foreach (var segment in rest.Split(PathUtil.Separator, StringSplitOptions.RemoveEmptyEntries))
                {
                    current = current + PathUtil.Separator + segment;
                    parts.Add((segment, Location.Folder(device.Id, current)));
                }
            }
        }

        for (var i = 0; i < parts.Count; i++)
            Breadcrumbs.Add(new Breadcrumb(parts[i].Item1, parts[i].Item2, i == parts.Count - 1));
        OnPropertyChanged(nameof(AddressText));
        OnPropertyChanged(nameof(Title));
        OnPropertyChanged(nameof(SearchPlaceholder));
    }

    public static string TitleFor(Location location)
    {
        if (location.IsHome) return "장치";
        var device = DeviceManager.Instance.Find(location.DeviceId);
        if (location.IsDeviceRoot) return device?.Name ?? "기기";
        var storage = device?.Storages.FirstOrDefault(s => Location.SamePath(s.RootPath, location.Path!));
        return storage?.Name ?? PathUtil.FileName(location.Path!);
    }

    public static ImageSource? IconFor(Location location, IconSize size)
    {
        if (location.IsHome) return ShellIcons.Stock(ShellIcons.SIID_DEVICECELLPHONE, size);
        var device = DeviceManager.Instance.Find(location.DeviceId);
        if (location.IsDeviceRoot) return ShellIcons.Stock(device?.StockIconId ?? ShellIcons.SIID_DEVICECELLPHONE, size);
        var storage = device?.Storages.FirstOrDefault(s => Location.SamePath(s.RootPath, location.Path!));
        if (storage is not null)
            return ShellIcons.Stock(storage.Removable ? ShellIcons.SIID_DRIVEREMOVE : ShellIcons.SIID_DRIVEFIXED, size);
        return ShellIcons.Folder(size);
    }
}
