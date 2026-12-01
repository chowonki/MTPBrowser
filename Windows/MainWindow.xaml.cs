using System.Collections.ObjectModel;
using System.Diagnostics;
using System.Runtime.InteropServices.WindowsRuntime;
using Microsoft.UI.Input;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media.Imaging;
using Windows.ApplicationModel.DataTransfer;
using Windows.Graphics;
using Windows.Storage;
using Windows.Storage.Pickers;
using Windows.System;

namespace MTPBrowser;

public sealed partial class MainWindow : Window
{
    private const string InternalFormat = "MTPBrowser.Items";
    private static DeviceService Dev => DeviceService.Shared;

    private Location current = Location.Home;
    private readonly Stack<Location> back = new();
    private readonly Stack<Location> forward = new();
    private List<DeviceInfo> devices = new();
    private List<FileItem> allItems = new();
    private readonly ObservableCollection<FileItem> shown = new();
    private readonly ObservableCollection<NavItem> nav = new();
    private int loadGeneration;
    private bool scanning;

    private string sortKey = "name";
    private bool ascending = true;
    private string viewMode = "details";

    private List<FileItem> clip = new();
    private bool clipCut;

    private readonly Queue<FileItem> thumbQueue = new();
    private bool thumbRunning;

    public MainWindow()
    {
        InitializeComponent();
        DetailsList.ItemsSource = shown;
        IconGrid.ItemsSource = shown;
        NavList.ItemsSource = nav;
        Breadcrumb.ItemClicked += Breadcrumb_ItemClicked;
        LoadSettings();
    }

    // MARK: - Setup

    private void Root_Loaded(object sender, RoutedEventArgs e)
    {
        ExtendsContentIntoTitleBar = true;
        SetTitleBar(TitleBar);
        AppWindow.TitleBar.PreferredHeightOption = TitleBarHeightOption.Tall;
        try { AppWindow.SetIcon(Path.Combine(AppContext.BaseDirectory, "Assets", "AppIcon.ico")); } catch { }
        double scale = Root.XamlRoot.RasterizationScale;
        AppWindow.Resize(new SizeInt32((int)(1180 * scale), (int)(760 * scale)));
        var area = DisplayArea.GetFromWindowId(AppWindow.Id, DisplayAreaFallback.Primary).WorkArea;
        AppWindow.Move(new PointInt32(area.X + (area.Width - AppWindow.Size.Width) / 2, area.Y + (area.Height - AppWindow.Size.Height) / 2));

        SetupAccelerators();
        RebuildNav();
        ApplyViewMode();
        UpdateSortMenu();
        Clipboard.ContentChanged += (_, _) => DispatcherQueue.TryEnqueue(UpdateCommands);

        var timer = DispatcherQueue.CreateTimer();
        timer.Interval = TimeSpan.FromSeconds(2.5);
        timer.Tick += async (_, _) => await ScanDevicesAsync();
        timer.Start();
        _ = ScanDevicesAsync();
        _ = LoadAsync();
    }

    private void SetupAccelerators()
    {
        void Add(VirtualKey key, VirtualKeyModifiers mods, Action action, bool textSafe = false)
        {
            var acc = new KeyboardAccelerator { Key = key, Modifiers = mods };
            acc.Invoked += (_, args) =>
            {
                if (!textSafe && FocusManager.GetFocusedElement(Root.XamlRoot) is TextBox) return;
                args.Handled = true;
                action();
            };
            Root.KeyboardAccelerators.Add(acc);
        }
        Add(VirtualKey.Left, VirtualKeyModifiers.Menu, GoBack, true);
        Add(VirtualKey.Right, VirtualKeyModifiers.Menu, GoForward, true);
        Add(VirtualKey.Up, VirtualKeyModifiers.Menu, GoUp, true);
        Add(VirtualKey.F5, VirtualKeyModifiers.None, () => _ = LoadAsync(), true);
        Add(VirtualKey.C, VirtualKeyModifiers.Control, () => CopySelection(false));
        Add(VirtualKey.X, VirtualKeyModifiers.Control, () => CopySelection(true));
        Add(VirtualKey.V, VirtualKeyModifiers.Control, () => _ = PasteAsync());
        Add(VirtualKey.Delete, VirtualKeyModifiers.None, () => _ = DeleteAsync());
        Add(VirtualKey.F2, VirtualKeyModifiers.None, () => _ = RenameAsync());
        Add(VirtualKey.N, VirtualKeyModifiers.Control | VirtualKeyModifiers.Shift, () => _ = NewFolderAsync());
        Add(VirtualKey.A, VirtualKeyModifiers.Control, SelectAll);
        Add(VirtualKey.F, VirtualKeyModifiers.Control, () => SearchBox.Focus(FocusState.Keyboard), true);
        Add(VirtualKey.E, VirtualKeyModifiers.Control, () => SearchBox.Focus(FocusState.Keyboard), true);
        Add(VirtualKey.Enter, VirtualKeyModifiers.Menu, () => _ = PropertiesAsync());
    }

    // MARK: - Devices

    private async Task ScanDevicesAsync()
    {
        if (scanning) return;
        scanning = true;
        try
        {
            var list = await Dev.ScanAsync();
            bool changed = list.Count != devices.Count
                || list.Zip(devices).Any(p => p.First.Id != p.Second.Id || p.First.Storages.Count != p.Second.Storages.Count || p.First.Error != p.Second.Error);
            devices = list;
            if (!changed) return;
            RebuildNav();
            if (current.DeviceId is string id && !devices.Any(d => d.Id == id && d.Error is null))
            {
                back.Clear(); forward.Clear();
                current = Location.Home;
                ShowInfo("기기 연결이 끊겼습니다.", InfoBarSeverity.Warning);
                await LoadAsync();
            }
            else if (current.IsHome) await LoadAsync();
        }
        catch (Exception e)
        {
            Log.Write("scan failed: " + e);
        }
        finally { scanning = false; }
    }

    private void RebuildNav()
    {
        nav.Clear();
        nav.Add(new NavItem("홈", "", Location.Home, 0));
        foreach (var d in devices)
        {
            var root = new Location(d.Id, "\\", d.Name);
            nav.Add(new NavItem(d.Name, "", d.Error is null ? root : null, 0, isDevice: true) { DeviceId = d.Id, Tip = d.Error ?? d.Name });
            foreach (var s in d.Storages)
                nav.Add(new NavItem(s.Name, "", new Location(d.Id, s.Path, s.Name), 1) { DeviceId = d.Id });
        }
        SyncNavSelection();
    }

    private void SyncNavSelection()
    {
        NavItem? best = null;
        foreach (var n in nav)
        {
            if (n.Location is null) continue;
            if (n.Location.Same(current)) { best = n; break; }
            if (n.Location.DeviceId == current.DeviceId && n.Location.Path != "\\" && current.Path.StartsWith(n.Location.Path + "\\", StringComparison.OrdinalIgnoreCase))
                best = n;
        }
        NavList.SelectedItem = best;
    }

    private void NavList_ItemClick(object sender, ItemClickEventArgs e)
    {
        if (e.ClickedItem is NavItem { Location: Location loc }) Navigate(loc);
        else if (e.ClickedItem is NavItem { Tip: string tip }) ShowInfo(tip, InfoBarSeverity.Informational);
    }

    private void NavList_RightTapped(object sender, RightTappedRoutedEventArgs e) { }

    // MARK: - Navigation

    private void Navigate(Location loc)
    {
        if (loc.Same(current)) { _ = LoadAsync(); return; }
        back.Push(current);
        forward.Clear();
        current = loc;
        SearchBox.Text = "";
        _ = LoadAsync();
    }

    private void GoBack()
    {
        if (back.Count == 0) return;
        forward.Push(current);
        current = back.Pop();
        _ = LoadAsync();
    }

    private void GoForward()
    {
        if (forward.Count == 0) return;
        back.Push(current);
        current = forward.Pop();
        _ = LoadAsync();
    }

    private void GoUp()
    {
        var up = UpLocation();
        if (up is not null) Navigate(up);
    }

    private Location? UpLocation()
    {
        if (current.IsHome) return null;
        if (current.IsDeviceRoot) return Location.Home;
        string parent = DeviceService.Parent(current.Path);
        var dev = devices.FirstOrDefault(d => d.Id == current.DeviceId);
        string title = parent == "\\" ? dev?.Name ?? "기기" : parent[(parent.LastIndexOf('\\') + 1)..];
        return new Location(current.DeviceId, parent, title);
    }

    private void Back_Click(object sender, RoutedEventArgs e) => GoBack();
    private void Forward_Click(object sender, RoutedEventArgs e) => GoForward();
    private void Up_Click(object sender, RoutedEventArgs e) => GoUp();
    private void Refresh_Click(object sender, RoutedEventArgs e) => _ = LoadAsync();

    private void Breadcrumb_ItemClicked(BreadcrumbBar sender, BreadcrumbBarItemClickedEventArgs args)
    {
        if (args.Item is Crumb c) Navigate(c.Location);
    }

    private async Task LoadAsync(IEnumerable<string>? selectNames = null)
    {
        int gen = ++loadGeneration;
        thumbQueue.Clear();
        Info.IsOpen = false;
        UpdateChrome();
        Loading.IsActive = true;
        EmptyState.Visibility = Visibility.Collapsed;
        try
        {
            List<FileItem> items;
            if (current.IsHome)
            {
                items = devices.Where(d => d.Error is null)
                    .SelectMany(d => d.Storages.Select(s => new FileItem(d.Id, s.Name, s.Path, ItemKind.Storage, 0, null) { DeviceName = d.Name }))
                    .ToList();
            }
            else
            {
                var entries = await Dev.ListAsync(current.DeviceId!, current.Path);
                if (gen != loadGeneration) return;
                var kind = current.IsDeviceRoot ? ItemKind.Storage : ItemKind.Folder;
                items = entries.Select(e => new FileItem(current.DeviceId!, e.Name, e.Path, e.IsFolder ? kind : ItemKind.File, e.Size, e.Modified)).ToList();
            }
            if (gen != loadGeneration) return;
            double tile = TileSize;
            foreach (var i in items) i.TileSize = tile;
            allItems = items;
            ApplyFilterSort();
            if (selectNames is not null)
            {
                var set = selectNames.Select(n => n.ToLowerInvariant()).ToHashSet();
                foreach (var i in shown.Where(i => set.Contains(i.Name.ToLowerInvariant()))) ActiveList.SelectedItems.Add(i);
                if (ActiveList.SelectedItems.Count > 0) ActiveList.ScrollIntoView(ActiveList.SelectedItems[0]);
            }
        }
        catch (Exception e)
        {
            if (gen != loadGeneration) return;
            Log.Write("load failed: " + e);
            allItems = new();
            ApplyFilterSort();
            ShowInfo("이 폴더를 열 수 없습니다: " + e.Message, InfoBarSeverity.Error);
        }
        finally
        {
            if (gen == loadGeneration) Loading.IsActive = false;
        }
    }

    private void UpdateChrome()
    {
        BackButton.IsEnabled = back.Count > 0;
        ForwardButton.IsEnabled = forward.Count > 0;
        UpButton.IsEnabled = !current.IsHome;

        var crumbs = new List<Crumb> { new("홈", Location.Home) };
        if (!current.IsHome)
        {
            var dev = devices.FirstOrDefault(d => d.Id == current.DeviceId);
            crumbs.Add(new Crumb(dev?.Name ?? "기기", new Location(current.DeviceId, "\\", dev?.Name ?? "기기")));
            string acc = "";
            foreach (var part in current.Path.Split('\\', StringSplitOptions.RemoveEmptyEntries))
            {
                acc += "\\" + part;
                crumbs.Add(new Crumb(part, new Location(current.DeviceId, acc, part)));
            }
        }
        Breadcrumb.ItemsSource = crumbs;

        string title = current.IsHome ? "홈" : crumbs[^1].Title;
        TitleText.Text = title;
        Title = $"{title} - MTP 탐색기";
        SearchBox.PlaceholderText = $"{title} 검색";
        string? glyph = current.IsHome ? "\uE80F" : current.IsDeviceRoot ? "\uE8EA" : null;
        var icon = glyph is null ? ShellIcons.Get(new FileItem("", "", "", ItemKind.Folder, 0, null), small: true) : null;
        TitleIcon.Source = icon;
        AddressIcon.Source = icon;
        TitleIcon.Visibility = AddressIcon.Visibility = glyph is null ? Visibility.Visible : Visibility.Collapsed;
        TitleGlyph.Visibility = AddressGlyph.Visibility = glyph is null ? Visibility.Collapsed : Visibility.Visible;
        if (glyph is not null) TitleGlyph.Glyph = AddressGlyph.Glyph = glyph;
        SyncNavSelection();
        UpdateCommands();
    }

    // MARK: - Sorting, filtering, views

    private void ApplyFilterSort()
    {
        string q = SearchBox.Text.Trim();
        IEnumerable<FileItem> items = allItems;
        if (q.Length > 0) items = items.Where(i => i.Name.Contains(q, StringComparison.CurrentCultureIgnoreCase));

        Func<FileItem, IComparable> key = sortKey switch
        {
            "date" => i => i.Modified ?? DateTime.MinValue,
            "type" => i => i.TypeText,
            "size" => i => i.Size,
            _ => i => i.Name,
        };
        var cmp = StringComparer.Create(System.Globalization.CultureInfo.CurrentCulture, ignoreCase: true);
        var ordered = items.OrderByDescending(i => i.IsFolder);
        ordered = ascending
            ? ordered.ThenBy(key, Comparer<IComparable>.Create((a, b) => a is string sa && b is string sb ? cmp.Compare(sa, sb) : a.CompareTo(b)))
            : ordered.ThenByDescending(key, Comparer<IComparable>.Create((a, b) => a is string sa && b is string sb ? cmp.Compare(sa, sb) : a.CompareTo(b)));
        var list = ordered.ToList();

        shown.Clear();
        foreach (var i in list) shown.Add(i);

        bool empty = shown.Count == 0;
        EmptyState.Visibility = empty ? Visibility.Visible : Visibility.Collapsed;
        if (empty)
        {
            if (current.IsHome)
            {
                EmptyGlyph.Glyph = "";
                EmptyText.Text = devices.Any(d => d.Error is not null)
                    ? "휴대폰 잠금을 풀고, USB 연결 알림에서 용도를 ‘파일 전송’으로 바꿔 주세요."
                    : "연결된 휴대 기기가 없습니다. USB로 휴대폰을 연결하고 ‘파일 전송’을 선택하세요.";
            }
            else
            {
                EmptyGlyph.Glyph = q.Length > 0 ? "" : "";
                EmptyText.Text = q.Length > 0 ? "검색 결과와 일치하는 항목이 없습니다." : "이 폴더는 비어 있습니다.";
            }
        }
        UpdateHeader();
        UpdateStatus();
    }

    private void Search_TextChanged(AutoSuggestBox sender, AutoSuggestBoxTextChangedEventArgs args)
    {
        if (args.Reason == AutoSuggestionBoxTextChangeReason.UserInput) ApplyFilterSort();
    }

    private void SetSort(string key, bool? asc = null)
    {
        if (asc is bool a) ascending = a;
        else if (sortKey == key) ascending = !ascending;
        else ascending = key is "name" or "type";
        sortKey = key;
        SaveSettings();
        UpdateSortMenu();
        ApplyFilterSort();
    }

    private void Header_Click(object sender, RoutedEventArgs e) => SetSort((string)((FrameworkElement)sender).Tag);
    private void SortItem_Click(object sender, RoutedEventArgs e) => SetSort((string)((FrameworkElement)sender).Tag, ascending);
    private void SortDir_Click(object sender, RoutedEventArgs e) => SetSort(sortKey, (string)((FrameworkElement)sender).Tag == "asc");

    private void UpdateSortMenu()
    {
        SortName.IsChecked = sortKey == "name";
        SortDate.IsChecked = sortKey == "date";
        SortType.IsChecked = sortKey == "type";
        SortSize.IsChecked = sortKey == "size";
        SortAsc.IsChecked = ascending;
        SortDesc.IsChecked = !ascending;
    }

    private void UpdateHeader()
    {
        string arrow = ascending ? "  ˄" : "  ˅";
        HeadNameText.Text = "이름" + (sortKey == "name" ? arrow : "");
        HeadDateText.Text = "수정한 날짜" + (sortKey == "date" ? arrow : "");
        HeadTypeText.Text = "유형" + (sortKey == "type" ? arrow : "");
        HeadSizeText.Text = "크기" + (sortKey == "size" ? arrow : "");
    }

    private double TileSize => viewMode switch { "xl" => 192, "large" => 96, _ => 48 };

    private void ApplyViewMode()
    {
        bool details = viewMode == "details";
        DetailsList.Visibility = details ? Visibility.Visible : Visibility.Collapsed;
        DetailsHeader.Visibility = details ? Visibility.Visible : Visibility.Collapsed;
        IconGrid.Visibility = details ? Visibility.Collapsed : Visibility.Visible;
        ViewXL.IsChecked = viewMode == "xl";
        ViewLarge.IsChecked = viewMode == "large";
        ViewMedium.IsChecked = viewMode == "medium";
        ViewDetails.IsChecked = details;
        StatusDetails.IsChecked = details;
        StatusIcons.IsChecked = viewMode == "large";
        double tile = TileSize;
        foreach (var i in allItems) i.TileSize = tile;
    }

    private void SetViewMode(string mode)
    {
        var selected = Selected;
        viewMode = mode;
        SaveSettings();
        ApplyViewMode();
        foreach (var i in selected) ActiveList.SelectedItems.Add(i);
    }

    private void ViewItem_Click(object sender, RoutedEventArgs e) => SetViewMode((string)((FrameworkElement)sender).Tag);
    private void StatusDetails_Click(object sender, RoutedEventArgs e) => SetViewMode("details");
    private void StatusIcons_Click(object sender, RoutedEventArgs e) => SetViewMode("large");

    private ListViewBase ActiveList => viewMode == "details" ? DetailsList : IconGrid;
    private List<FileItem> Selected => ActiveList.SelectedItems.Cast<FileItem>().ToList();

    private void SelectAll() => ActiveList.SelectAll();
    private void SelectAll_Click(object sender, RoutedEventArgs e) => SelectAll();
    private void SelectNone_Click(object sender, RoutedEventArgs e) => ActiveList.SelectedItems.Clear();
    private void SelectInvert_Click(object sender, RoutedEventArgs e)
    {
        var sel = Selected.ToHashSet();
        ActiveList.SelectedItems.Clear();
        foreach (var i in shown.Where(i => !sel.Contains(i))) ActiveList.SelectedItems.Add(i);
    }

    private void Items_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        UpdateStatus();
        UpdateCommands();
    }

    private void UpdateStatus()
    {
        string s = $"{shown.Count:N0}개 항목";
        var sel = ActiveList.SelectedItems.Cast<FileItem>().ToList();
        if (sel.Count > 0)
        {
            s += $"   |   {sel.Count:N0}개 항목 선택함";
            if (sel.All(i => !i.IsFolder)) s += " " + Format.Size(sel.Sum(i => (double)i.Size));
        }
        StatusText.Text = s;
    }

    private void UpdateCommands()
    {
        bool inFolder = !current.IsHome;
        var sel = ActiveList.SelectedItems.Cast<FileItem>().ToList();
        bool files = sel.Count > 0 && sel.All(i => i.Kind != ItemKind.Storage);
        NewFolderButton.IsEnabled = inFolder && !current.IsDeviceRoot;
        UploadButton.IsEnabled = inFolder && !current.IsDeviceRoot;
        CutButton.IsEnabled = files;
        CopyButton.IsEnabled = files;
        DeleteButton.IsEnabled = files;
        DownloadButton.IsEnabled = files;
        RenameButton.IsEnabled = files && sel.Count == 1;
        PropertiesButton.IsEnabled = true;
        bool canPaste = false;
        if (inFolder && !current.IsDeviceRoot)
        {
            try
            {
                var view = Clipboard.GetContent();
                canPaste = view.Contains(InternalFormat) ? clip.Count > 0 : view.Contains(StandardDataFormats.StorageItems);
            }
            catch { }
        }
        PasteButton.IsEnabled = canPaste;
    }

    // MARK: - Opening

    private void Items_DoubleTapped(object sender, DoubleTappedRoutedEventArgs e)
    {
        if ((e.OriginalSource as FrameworkElement)?.DataContext is FileItem item) _ = OpenAsync(item);
    }

    private void Items_KeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key == VirtualKey.Enter && Selected.Count > 0)
        {
            e.Handled = true;
            var sel = Selected;
            if (sel.Count == 1) _ = OpenAsync(sel[0]);
            else foreach (var f in sel.Where(i => !i.IsFolder)) _ = OpenAsync(f);
        }
        else if (e.Key == VirtualKey.Back)
        {
            e.Handled = true;
            GoBack();
        }
    }

    private async Task OpenAsync(FileItem item)
    {
        if (item.IsFolder)
        {
            Navigate(new Location(item.DeviceId, item.Path, item.Name));
            return;
        }
        var job = new TransferJob("열기 위해 복사", ShortName(current), "임시 폴더") { };
        string? path = null;
        bool ok = await RunJobAsync(job, async () =>
        {
            await FileOps.MeasureAsync(new[] { item }, job);
            job.Measuring = false;
            path = (await FileOps.DownloadAsync(new[] { item }, FileOps.NewTempFolder(), job, null)).FirstOrDefault();
        });
        if (ok && path is not null)
        {
            try { Process.Start(new ProcessStartInfo(path) { UseShellExecute = true }); }
            catch (Exception e) { ShowInfo("파일을 열 수 없습니다: " + e.Message, InfoBarSeverity.Error); }
        }
    }

    // MARK: - Context menus

    private void Items_RightTapped(object sender, RightTappedRoutedEventArgs e)
    {
        var list = (ListViewBase)sender;
        var item = (e.OriginalSource as FrameworkElement)?.DataContext as FileItem;
        MenuFlyout menu;
        if (item is not null)
        {
            if (!list.SelectedItems.Contains(item))
            {
                list.SelectedItems.Clear();
                list.SelectedItems.Add(item);
            }
            menu = ItemMenu(item);
        }
        else
        {
            list.SelectedItems.Clear();
            menu = BackgroundMenu();
        }
        menu.ShowAt(list, new FlyoutShowOptions { Position = e.GetPosition(list) });
        e.Handled = true;
    }

    private static MenuFlyoutItem MI(string text, string glyph, Action action, bool enabled = true, string? shortcut = null)
    {
        var mi = new MenuFlyoutItem { Text = text, Icon = new FontIcon { Glyph = glyph }, IsEnabled = enabled };
        if (shortcut is not null) mi.KeyboardAcceleratorTextOverride = shortcut;
        mi.Click += (_, _) => action();
        return mi;
    }

    private MenuFlyout ItemMenu(FileItem item)
    {
        var sel = Selected;
        bool storage = item.Kind == ItemKind.Storage;
        var m = new MenuFlyout();
        m.Items.Add(MI("열기", item.IsFolder ? "" : "", () => _ = OpenAsync(item), shortcut: "Enter"));
        if (!storage)
        {
            m.Items.Add(MI("PC로 복사...", "", () => _ = DownloadToAsync()));
            m.Items.Add(new MenuFlyoutSeparator());
            m.Items.Add(MI("잘라내기", "", () => CopySelection(true), shortcut: "Ctrl+X"));
            m.Items.Add(MI("복사", "", () => CopySelection(false), shortcut: "Ctrl+C"));
            m.Items.Add(MI("이름 바꾸기", "", () => _ = RenameAsync(), sel.Count == 1, "F2"));
            m.Items.Add(MI("삭제", "", () => _ = DeleteAsync(), shortcut: "Delete"));
        }
        m.Items.Add(new MenuFlyoutSeparator());
        m.Items.Add(MI("속성", "", () => _ = PropertiesAsync(), shortcut: "Alt+Enter"));
        return m;
    }

    private MenuFlyout BackgroundMenu()
    {
        var m = new MenuFlyout();
        var view = new MenuFlyoutSubItem { Text = "보기", Icon = new FontIcon { Glyph = "" } };
        foreach (var (text, tag) in new[] { ("아주 큰 아이콘", "xl"), ("큰 아이콘", "large"), ("보통 아이콘", "medium"), ("자세히", "details") })
        {
            var r = new RadioMenuFlyoutItem { Text = text, GroupName = "ctxview", IsChecked = viewMode == tag };
            r.Click += (_, _) => SetViewMode(tag);
            view.Items.Add(r);
        }
        var sort = new MenuFlyoutSubItem { Text = "정렬 기준", Icon = new FontIcon { Glyph = "" } };
        foreach (var (text, tag) in new[] { ("이름", "name"), ("수정한 날짜", "date"), ("유형", "type"), ("크기", "size") })
        {
            var r = new RadioMenuFlyoutItem { Text = text, GroupName = "ctxsort", IsChecked = sortKey == tag };
            r.Click += (_, _) => SetSort(tag, ascending);
            sort.Items.Add(r);
        }
        sort.Items.Add(new MenuFlyoutSeparator());
        var asc = new RadioMenuFlyoutItem { Text = "오름차순", GroupName = "ctxdir", IsChecked = ascending };
        asc.Click += (_, _) => SetSort(sortKey, true);
        var desc = new RadioMenuFlyoutItem { Text = "내림차순", GroupName = "ctxdir", IsChecked = !ascending };
        desc.Click += (_, _) => SetSort(sortKey, false);
        sort.Items.Add(asc);
        sort.Items.Add(desc);
        m.Items.Add(view);
        m.Items.Add(sort);
        m.Items.Add(MI("새로 고침", "", () => _ = LoadAsync(), shortcut: "F5"));
        bool folder = !current.IsHome && !current.IsDeviceRoot;
        if (folder)
        {
            m.Items.Add(new MenuFlyoutSeparator());
            m.Items.Add(MI("붙여넣기", "", () => _ = PasteAsync(), PasteButton.IsEnabled, "Ctrl+V"));
            m.Items.Add(MI("새 폴더", "", () => _ = NewFolderAsync(), shortcut: "Ctrl+Shift+N"));
            m.Items.Add(MI("PC에서 가져오기...", "", () => _ = UploadWithPickerAsync()));
        }
        m.Items.Add(new MenuFlyoutSeparator());
        m.Items.Add(MI("속성", "", () => _ = PropertiesAsync()));
        return m;
    }

    // MARK: - Commands

    private void NewFolder_Click(object sender, RoutedEventArgs e) => _ = NewFolderAsync();
    private void Cut_Click(object sender, RoutedEventArgs e) => CopySelection(true);
    private void Copy_Click(object sender, RoutedEventArgs e) => CopySelection(false);
    private void Paste_Click(object sender, RoutedEventArgs e) => _ = PasteAsync();
    private void Rename_Click(object sender, RoutedEventArgs e) => _ = RenameAsync();
    private void Delete_Click(object sender, RoutedEventArgs e) => _ = DeleteAsync();
    private void DownloadTo_Click(object sender, RoutedEventArgs e) => _ = DownloadToAsync();
    private void Upload_Click(object sender, RoutedEventArgs e) => _ = UploadWithPickerAsync();
    private void Properties_Click(object sender, RoutedEventArgs e) => _ = PropertiesAsync();

    private bool CanModify => !current.IsHome && !current.IsDeviceRoot;

    private async Task NewFolderAsync()
    {
        if (!CanModify) return;
        var names = allItems.Select(i => i.Name.ToLowerInvariant()).ToHashSet();
        string suggestion = "새 폴더";
        for (int i = 2; names.Contains(suggestion.ToLowerInvariant()); i++) suggestion = $"새 폴더 ({i})";
        string? name = await AskNameAsync("새 폴더", suggestion, "만들기", selectStem: false);
        if (name is null) return;
        try
        {
            await Dev.CreateFolderAsync(current.DeviceId!, DeviceService.Join(current.Path, name));
            await LoadAsync(new[] { name });
        }
        catch (Exception e) { ShowInfo("폴더를 만들 수 없습니다: " + e.Message, InfoBarSeverity.Error); }
    }

    private async Task RenameAsync()
    {
        var sel = Selected;
        if (sel.Count != 1 || sel[0].Kind == ItemKind.Storage) return;
        var item = sel[0];
        string? name = await AskNameAsync("이름 바꾸기", item.Name, "이름 바꾸기", selectStem: !item.IsFolder);
        if (name is null || name == item.Name) return;
        if (allItems.Any(i => i != item && string.Equals(i.Name, name, StringComparison.OrdinalIgnoreCase)))
        {
            ShowInfo($"이 위치에 이름이 “{name}”인 항목이 이미 있습니다.", InfoBarSeverity.Warning);
            return;
        }
        try
        {
            await Dev.RenameAsync(item.DeviceId, item.Path, name);
            await LoadAsync(new[] { name });
        }
        catch (Exception e) { ShowInfo("이름을 바꿀 수 없습니다: " + e.Message, InfoBarSeverity.Error); }
    }

    private async Task<string?> AskNameAsync(string title, string initial, string primary, bool selectStem)
    {
        var box = new TextBox { Text = initial, Width = 360 };
        var error = new TextBlock { Foreground = (Microsoft.UI.Xaml.Media.Brush)Application.Current.Resources["SystemFillColorCriticalBrush"], FontSize = 12, Margin = new Thickness(0, 6, 0, 0) };
        var panel = new StackPanel();
        panel.Children.Add(box);
        panel.Children.Add(error);
        var dialog = new ContentDialog
        {
            Title = title,
            Content = panel,
            PrimaryButtonText = primary,
            CloseButtonText = "취소",
            DefaultButton = ContentDialogButton.Primary,
            XamlRoot = Root.XamlRoot,
        };
        char[] bad = Path.GetInvalidFileNameChars();
        void Validate()
        {
            string t = box.Text.Trim();
            string? msg = t.Length == 0 ? "이름을 입력하세요."
                : t.IndexOfAny(bad) >= 0 ? "파일 이름에는 \\ / : * ? \" < > | 문자를 사용할 수 없습니다."
                : null;
            error.Text = msg ?? "";
            dialog.IsPrimaryButtonEnabled = msg is null;
        }
        box.TextChanged += (_, _) => Validate();
        box.Loaded += (_, _) =>
        {
            box.Focus(FocusState.Programmatic);
            int len = selectStem ? Path.GetFileNameWithoutExtension(initial).Length : initial.Length;
            box.Select(0, len);
        };
        Validate();
        return await dialog.ShowAsync() == ContentDialogResult.Primary ? box.Text.Trim() : null;
    }

    private async Task DeleteAsync()
    {
        var sel = Selected.Where(i => i.Kind != ItemKind.Storage).ToList();
        if (sel.Count == 0) return;
        string what = sel.Count == 1
            ? (sel[0].IsFolder ? $"“{sel[0].Name}” 폴더와 그 안의 모든 항목을" : $"“{sel[0].Name}” 파일을")
            : $"이 {sel.Count}개 항목을";
        var dialog = new ContentDialog
        {
            Title = sel.Count == 1 ? (sel[0].IsFolder ? "폴더 삭제" : "파일 삭제") : "여러 항목 삭제",
            Content = new TextBlock { Text = $"{what} 영구적으로 삭제하시겠습니까?\n휴대 기기에는 휴지통이 없어 되돌릴 수 없습니다.", TextWrapping = TextWrapping.Wrap },
            PrimaryButtonText = "삭제",
            CloseButtonText = "취소",
            DefaultButton = ContentDialogButton.Close,
            XamlRoot = Root.XamlRoot,
        };
        if (await dialog.ShowAsync() != ContentDialogResult.Primary) return;
        Loading.IsActive = true;
        try
        {
            foreach (var i in sel) await Dev.DeleteAsync(i.DeviceId, i.Path, i.IsFolder);
        }
        catch (Exception e) { ShowInfo("삭제하지 못했습니다: " + e.Message, InfoBarSeverity.Error); }
        await LoadAsync();
    }

    private async Task PropertiesAsync()
    {
        var sel = Selected;
        var grid = new Grid { ColumnSpacing = 16, RowSpacing = 8 };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(320) });
        void Row(string label, string value)
        {
            int r = grid.RowDefinitions.Count;
            grid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            var l = new TextBlock { Text = label, Foreground = (Microsoft.UI.Xaml.Media.Brush)Application.Current.Resources["TextFillColorSecondaryBrush"] };
            var v = new TextBlock { Text = value, TextWrapping = TextWrapping.Wrap, IsTextSelectionEnabled = true };
            Grid.SetRow(l, r); Grid.SetRow(v, r); Grid.SetColumn(v, 1);
            grid.Children.Add(l); grid.Children.Add(v);
        }
        string title;
        if (sel.Count == 0)
        {
            title = current.IsHome ? "홈" : current.Title;
            Row("위치", current.IsHome ? "홈" : PathText(current));
            Row("항목", $"{allItems.Count:N0}개 (폴더 {allItems.Count(i => i.IsFolder):N0}개)");
            if (!current.IsHome) Row("파일 크기 합계", Format.Size(allItems.Sum(i => (double)i.Size)));
        }
        else if (sel.Count == 1)
        {
            var i = sel[0];
            title = i.Name;
            Row("이름", i.Name);
            Row("유형", i.TypeText);
            Row("위치", i.Kind == ItemKind.Storage ? i.DeviceName ?? "" : PathText(current));
            if (!i.IsFolder) Row("크기", $"{Format.Size(i.Size)} ({i.Size:N0}바이트)");
            if (i.ModifiedText.Length > 0) Row("수정한 날짜", i.Modified!.Value.ToString("yyyy년 M월 d일 dddd, tt h:mm:ss"));
        }
        else
        {
            title = $"{sel.Count}개 항목";
            Row("선택", $"파일 {sel.Count(i => !i.IsFolder):N0}개, 폴더 {sel.Count(i => i.IsFolder):N0}개");
            Row("위치", PathText(current));
            Row("파일 크기 합계", Format.Size(sel.Sum(i => (double)i.Size)) + (sel.Any(i => i.IsFolder) ? " (폴더 안 항목 제외)" : ""));
        }
        await new ContentDialog
        {
            Title = $"{title} 속성",
            Content = grid,
            CloseButtonText = "확인",
            DefaultButton = ContentDialogButton.Close,
            XamlRoot = Root.XamlRoot,
        }.ShowAsync();
    }

    private string PathText(Location loc)
    {
        var dev = devices.FirstOrDefault(d => d.Id == loc.DeviceId);
        return (dev?.Name ?? "기기") + loc.Path.TrimEnd('\\');
    }

    private string ShortName(Location loc) => loc.IsHome ? "홈" : $"“{loc.Title}”";

    // MARK: - Transfers

    private async Task<bool> RunJobAsync(TransferJob job, Func<Task> work)
    {
        ProgressWindow.Add(job);
        try
        {
            await work();
            return true;
        }
        catch (Exception e) when (job.Cancel.IsCancellationRequested || e is OperationCanceledException)
        {
            return false;
        }
        catch (Exception e)
        {
            Log.Write("transfer failed: " + e);
            ShowInfo($"{job.Verb}하지 못했습니다: {e.Message}", InfoBarSeverity.Error);
            return false;
        }
        finally
        {
            ProgressWindow.Remove(job);
        }
    }

    private async Task DownloadToAsync()
    {
        var sel = Selected.Where(i => i.Kind != ItemKind.Storage).ToList();
        if (sel.Count == 0) return;
        var picker = new FolderPicker { SuggestedStartLocation = PickerLocationId.Downloads, CommitButtonText = "여기로 복사" };
        picker.FileTypeFilter.Add("*");
        WinRT.Interop.InitializeWithWindow.Initialize(picker, WinRT.Interop.WindowNative.GetWindowHandle(this));
        var folder = await picker.PickSingleFolderAsync();
        if (folder is null) return;
        await DownloadAsync(sel, folder.Path, folder.DisplayName, reveal: true);
    }

    private async Task<List<string>?> DownloadAsync(List<FileItem> items, string folder, string folderName, bool reveal)
    {
        var job = new TransferJob("복사", ShortName(current), $"“{folderName}”");
        List<string>? result = null;
        var resolver = new ConflictResolver();
        bool ok = await RunJobAsync(job, async () =>
        {
            await FileOps.MeasureAsync(items, job);
            job.Measuring = false;
            result = await FileOps.DownloadAsync(items, folder, job, resolver);
        });
        if (ok && reveal && result is { Count: > 0 })
        {
            try { Process.Start("explorer.exe", $"/select,\"{result[0]}\""); } catch { }
        }
        return ok ? result : null;
    }

    private async Task UploadWithPickerAsync()
    {
        if (!CanModify) return;
        var picker = new FileOpenPicker { SuggestedStartLocation = PickerLocationId.Downloads, CommitButtonText = "이 폴더로 복사" };
        picker.FileTypeFilter.Add("*");
        WinRT.Interop.InitializeWithWindow.Initialize(picker, WinRT.Interop.WindowNative.GetWindowHandle(this));
        var files = await picker.PickMultipleFilesAsync();
        if (files is null || files.Count == 0) return;
        await UploadAsync(files.Select(f => f.Path).ToList(), "PC");
    }

    private async Task UploadAsync(List<string> paths, string sourceName)
    {
        if (!CanModify || paths.Count == 0) return;
        var target = current;
        var job = new TransferJob("복사", sourceName, ShortName(target));
        var resolver = new ConflictResolver();
        await RunJobAsync(job, async () =>
        {
            await Task.Run(() => FileOps.MeasureLocal(paths, job));
            job.Measuring = false;
            await FileOps.UploadAsync(paths, target.DeviceId!, target.Path, job, resolver);
        });
        if (target.Same(current)) await LoadAsync(paths.Select(p => Path.GetFileName(p.TrimEnd('\\'))));
    }

    // MARK: - Clipboard

    private void CopySelection(bool cut)
    {
        var sel = Selected.Where(i => i.Kind != ItemKind.Storage).ToList();
        if (sel.Count == 0) return;
        clip = sel;
        clipCut = cut;
        var package = new DataPackage { RequestedOperation = cut ? DataPackageOperation.Move : DataPackageOperation.Copy };
        package.SetData(InternalFormat, string.Join("\n", sel.Select(i => i.Path)));
        if (!cut) package.SetDataProvider(StandardDataFormats.StorageItems, request => ProvideFiles(request, sel));
        Clipboard.SetContent(package);
        UpdateCommands();
    }

    /// <summary>Delay-rendered StorageItems: the files are copied from the phone only when Explorer asks for them.</summary>
    private void ProvideFiles(DataProviderRequest request, List<FileItem> items)
    {
        var deferral = request.GetDeferral();
        DispatcherQueue.TryEnqueue(async () =>
        {
            try
            {
                string folder = FileOps.NewTempFolder();
                var paths = await DownloadAsync(items, folder, "임시 폴더", reveal: false);
                var storage = new List<IStorageItem>();
                foreach (var p in paths ?? new())
                {
                    if (Directory.Exists(p)) storage.Add(await StorageFolder.GetFolderFromPathAsync(p));
                    else if (File.Exists(p)) storage.Add(await StorageFile.GetFileFromPathAsync(p));
                }
                request.SetData(storage);
            }
            catch (Exception e) { Log.Write("provide files failed: " + e); }
            finally { deferral.Complete(); }
        });
    }

    private async Task PasteAsync()
    {
        if (!CanModify) return;
        DataPackageView view;
        try { view = Clipboard.GetContent(); } catch { return; }
        if (view.Contains(InternalFormat))
        {
            if (clip.Count > 0) await PasteInternalAsync();
            return;
        }
        if (view.Contains(StandardDataFormats.StorageItems))
        {
            var items = await view.GetStorageItemsAsync();
            await UploadAsync(items.Select(i => i.Path).Where(p => !string.IsNullOrEmpty(p)).ToList(), "PC");
        }
    }

    /// <summary>Phone → phone copy/move: through a temporary folder on this PC.</summary>
    private async Task PasteInternalAsync()
    {
        var items = clip.ToList();
        var target = current;
        bool cut = clipCut;
        if (cut && items.All(i => i.DeviceId == target.DeviceId && string.Equals(DeviceService.Parent(i.Path), target.Path, StringComparison.OrdinalIgnoreCase)))
            return; // moving into the same folder is a no-op
        if (items.Any(i => i.IsFolder && i.DeviceId == target.DeviceId && (target.Path + "\\").StartsWith(i.Path + "\\", StringComparison.OrdinalIgnoreCase)))
        {
            ShowInfo("대상 폴더가 원본 폴더의 하위 폴더입니다.", InfoBarSeverity.Warning);
            return;
        }
        var job = new TransferJob(cut ? "이동" : "복사", "휴대폰", ShortName(target));
        var resolver = new ConflictResolver();
        string temp = FileOps.NewTempFolder();
        bool ok = await RunJobAsync(job, async () =>
        {
            await FileOps.MeasureAsync(items, job);
            job.Total *= 2; // down + up
            job.Measuring = false;
            var local = await FileOps.DownloadAsync(items, temp, job, null);
            job.FilesDone = 0;
            await FileOps.UploadAsync(local, target.DeviceId!, target.Path, job, resolver);
            if (cut) foreach (var i in items) await Dev.DeleteAsync(i.DeviceId, i.Path, i.IsFolder);
        });
        try { Directory.Delete(temp, true); } catch { }
        if (ok && cut)
        {
            clip.Clear();
            try { Clipboard.Clear(); } catch { }
        }
        if (target.Same(current)) await LoadAsync(items.Select(i => i.Name));
    }

    // MARK: - Drag and drop

    private void Items_DragItemsStarting(object sender, DragItemsStartingEventArgs e)
    {
        var items = e.Items.Cast<FileItem>().Where(i => i.Kind != ItemKind.Storage).ToList();
        if (items.Count == 0) { e.Cancel = true; return; }
        e.Data.RequestedOperation = DataPackageOperation.Copy;
        e.Data.SetData(InternalFormat, string.Join("\n", items.Select(i => i.Path)));
        e.Data.SetDataProvider(StandardDataFormats.StorageItems, request => ProvideFiles(request, items));
    }

    private void Content_DragOver(object sender, DragEventArgs e)
    {
        if (!CanModify || e.DataView.Contains(InternalFormat) || !e.DataView.Contains(StandardDataFormats.StorageItems))
        {
            e.AcceptedOperation = DataPackageOperation.None;
            return;
        }
        e.AcceptedOperation = DataPackageOperation.Copy;
        e.DragUIOverride.Caption = $"{current.Title}(으)로 복사";
        e.DragUIOverride.IsGlyphVisible = true;
    }

    private async void Content_Drop(object sender, DragEventArgs e)
    {
        if (!CanModify || e.DataView.Contains(InternalFormat) || !e.DataView.Contains(StandardDataFormats.StorageItems)) return;
        var deferral = e.GetDeferral();
        List<string> paths;
        try
        {
            var items = await e.DataView.GetStorageItemsAsync();
            paths = items.Select(i => i.Path).Where(p => !string.IsNullOrEmpty(p)).ToList();
        }
        finally { deferral.Complete(); }
        await UploadAsync(paths, "PC");
    }

    // MARK: - Thumbnails

    private void IconGrid_ContainerContentChanging(ListViewBase sender, ContainerContentChangingEventArgs args)
    {
        if (args.InRecycleQueue || args.Item is not FileItem item) return;
        if (!item.HasThumbnail || item.ThumbnailRequested) return;
        item.ThumbnailRequested = true;
        thumbQueue.Enqueue(item);
        if (!thumbRunning) _ = PumpThumbnailsAsync();
    }

    private async Task PumpThumbnailsAsync()
    {
        thumbRunning = true;
        try
        {
            while (thumbQueue.Count > 0)
            {
                var item = thumbQueue.Dequeue();
                int gen = loadGeneration;
                var bytes = await Dev.ThumbnailAsync(item.DeviceId, item.Path);
                if (bytes is null || gen != loadGeneration) { if (gen != loadGeneration) item.ThumbnailRequested = false; continue; }
                try
                {
                    var bmp = new BitmapImage();
                    using var ms = new MemoryStream(bytes);
                    await bmp.SetSourceAsync(ms.AsRandomAccessStream());
                    item.LargeIcon = bmp;
                }
                catch { }
            }
        }
        finally { thumbRunning = false; }
    }

    // MARK: - Messages & settings

    private void ShowInfo(string message, InfoBarSeverity severity)
    {
        Info.Message = message;
        Info.Severity = severity;
        Info.IsOpen = true;
    }

    private static string SettingsPath
    {
        get
        {
            string dir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "MTPBrowser");
            Directory.CreateDirectory(dir);
            return Path.Combine(dir, "settings.txt");
        }
    }

    private void LoadSettings()
    {
        try
        {
            foreach (var line in File.ReadAllLines(SettingsPath))
            {
                var kv = line.Split('=', 2);
                if (kv.Length != 2) continue;
                switch (kv[0])
                {
                    case "view" when kv[1] is "xl" or "large" or "medium" or "details": viewMode = kv[1]; break;
                    case "sort" when kv[1] is "name" or "date" or "type" or "size": sortKey = kv[1]; break;
                    case "ascending": ascending = kv[1] != "0"; break;
                }
            }
        }
        catch { }
    }

    private void SaveSettings()
    {
        try { File.WriteAllLines(SettingsPath, new[] { $"view={viewMode}", $"sort={sortKey}", $"ascending={(ascending ? 1 : 0)}" }); }
        catch { }
    }
}
