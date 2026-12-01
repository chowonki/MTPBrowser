using System.Collections.Specialized;
using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Threading;
using MtpExplorer.Models;
using MtpExplorer.Services;
using MtpExplorer.ViewModels;

namespace MtpExplorer.Views;

public partial class MainWindow : Window
{
    private readonly MainViewModel _vm = new();
    private BrowserTab? _tab;
    private bool _syncingSelection;
    private readonly DispatcherTimer _deviceDebounce = new() { Interval = TimeSpan.FromMilliseconds(700) };
    private readonly DispatcherTimer _thumbTimer = new() { Interval = TimeSpan.FromMilliseconds(120) };
    private readonly DispatcherTimer _previewTimer = new() { Interval = TimeSpan.FromMilliseconds(250) };
    private readonly DispatcherTimer _statusTimer = new() { Interval = TimeSpan.FromSeconds(6) };
    private readonly DispatcherTimer _problemTimer = new() { Interval = TimeSpan.FromSeconds(3) };
    private CancellationTokenSource? _previewCts;

    public MainWindow()
    {
        InitializeComponent();
        DataContext = _vm;
        RestoreWindowBounds();

        _vm.PropertyChanged += OnViewModelPropertyChanged;
        _vm.Tabs.CollectionChanged += (_, _) => UpdateTabWidth();
        TitleBar.SizeChanged += (_, _) => UpdateTabWidth();

        DetailsList.SelectionChanged += OnListSelectionChanged;
        IconList.SelectionChanged += OnListSelectionChanged;
        IconList.AddHandler(ScrollViewer.ScrollChangedEvent, new ScrollChangedEventHandler((_, _) => ScheduleThumbnails()));
        IconList.SizeChanged += (_, _) => ScheduleThumbnails();
        HookListInput(DetailsList);
        HookListInput(IconList);
        ContentHost.PreviewMouseRightButtonUp += OnContentRightClick;
        ContentHost.PreviewMouseWheel += OnContentMouseWheel;

        _deviceDebounce.Tick += async (_, _) =>
        {
            _deviceDebounce.Stop();
            await RefreshDevicesAsync();
        };
        _thumbTimer.Tick += (_, _) =>
        {
            _thumbTimer.Stop();
            RequestVisibleThumbnails();
        };
        _previewTimer.Tick += (_, _) =>
        {
            _previewTimer.Stop();
            _ = LoadPreviewAsync();
        };
        // 휴대폰 잠금 해제·‘파일 전송’ 선택을 기다리는 동안은 몇 초마다 다시 확인
        _problemTimer.Tick += (_, _) =>
        {
            if (DeviceManager.Instance.Devices.Any(d => d.Problem is not null) && !_deviceDebounce.IsEnabled)
                _deviceDebounce.Start();
        };
        _problemTimer.Start();
        _statusTimer.Tick += (_, _) =>
        {
            _statusTimer.Stop();
            TransferStatus.Text = "";
        };

        TransferEngine.Instance.ConflictResolver = request => Dialogs.AskConflict(this, request);
        DeviceManager.Instance.DeviceRemoved += OnDeviceRemoved;
        CopyProgressWindow.Attach(this);

        PreviewKeyDown += OnWindowKeyDown;
        PreviewMouseDown += OnWindowMouseDown;
        StateChanged += (_, _) => UpdateMaximizedState();
        Closing += OnWindowClosing;
        Loaded += OnLoaded;

        ApplyPaneLayout();
    }

    private async void OnLoaded(object sender, RoutedEventArgs e)
    {
        UpdateMaximizedState();
        _vm.NewTab();
        await RefreshDevicesAsync();

        // 휴대폰이 하나뿐이면 탐색기처럼 바로 그 휴대폰을 엽니다.
        if (_vm.SelectedTab is { IsHome: true } tab && DeviceManager.Instance.Devices.Count == 1)
        {
            var only = DeviceManager.Instance.Devices[0];
            await tab.NavigateAsync(only.Storages.Count == 1
                ? Location.Folder(only.Id, only.Storages[0].RootPath)
                : Location.Device(only.Id));
        }
    }

    // ═════════════ 창 테두리 / 제목 표시줄 ═════════════

    private const int WM_NCHITTEST = 0x0084;
    private const int WM_NCMOUSEMOVE = 0x00A0;
    private const int WM_NCLBUTTONDOWN = 0x00A1;
    private const int WM_NCLBUTTONUP = 0x00A2;
    private const int WM_NCMOUSELEAVE = 0x02A2;
    private const int HTMAXBUTTON = 9;

    protected override void OnSourceInitialized(EventArgs e)
    {
        base.OnSourceInitialized(e);
        if (PresentationSource.FromVisual(this) is HwndSource source)
            source.AddHook(WndProc);

        // Mica는 Windows 11부터. Windows 10에서는 단색 배경을 깔아 제목 표시줄이 검게 보이지 않게 합니다.
        if (Environment.OSVersion.Version.Build < 22000)
            SetResourceReference(BackgroundProperty, "SolidBackgroundFillColorBaseBrush");
    }

    private IntPtr WndProc(IntPtr hwnd, int msg, IntPtr wParam, IntPtr lParam, ref bool handled)
    {
        switch (msg)
        {
            case Interop.NativeMethods.WM_DEVICECHANGE:
                _deviceDebounce.Stop();
                _deviceDebounce.Start();
                break;

            // Windows 11 스냅 레이아웃: 최대화 버튼 위에서 HTMAXBUTTON을 돌려줍니다.
            case WM_NCHITTEST:
                if (IsOverMaxButton(lParam))
                {
                    CaptionHover.SetIsHovered(MaxButton, true);
                    handled = true;
                    return new IntPtr(HTMAXBUTTON);
                }
                CaptionHover.SetIsHovered(MaxButton, false);
                break;
            case WM_NCMOUSEMOVE:
                if (wParam.ToInt32() != HTMAXBUTTON) CaptionHover.SetIsHovered(MaxButton, false);
                break;
            case WM_NCMOUSELEAVE:
                CaptionHover.SetIsHovered(MaxButton, false);
                break;
            case WM_NCLBUTTONDOWN:
                if (wParam.ToInt32() == HTMAXBUTTON) handled = true;
                break;
            case WM_NCLBUTTONUP:
                if (wParam.ToInt32() == HTMAXBUTTON)
                {
                    handled = true;
                    ToggleMaximize();
                }
                break;
        }
        return IntPtr.Zero;
    }

    private bool IsOverMaxButton(IntPtr lParam)
    {
        if (!MaxButton.IsVisible) return false;
        var x = unchecked((short)(long)lParam);
        var y = unchecked((short)((long)lParam >> 16));
        try
        {
            var p = MaxButton.PointFromScreen(new Point(x, y));
            return p.X >= 0 && p.Y >= 0 && p.X < MaxButton.ActualWidth && p.Y < MaxButton.ActualHeight;
        }
        catch (InvalidOperationException)
        {
            return false;
        }
    }

    [DllImport("user32.dll")]
    private static extern int GetSystemMetricsForDpi(int nIndex, uint dpi);

    private void UpdateMaximizedState()
    {
        var maximized = WindowState == WindowState.Maximized;
        MaxButton.Content = maximized ? "" : "";
        MaxButton.ToolTip = maximized ? "이전 크기로 복원" : "최대화";

        // 최대화하면 WindowChrome 창이 화면 밖으로 테두리만큼 넘치므로 안쪽으로 당깁니다.
        if (maximized)
        {
            double inset = 8;
            try
            {
                var dpi = VisualTreeHelper.GetDpi(this);
                var px = GetSystemMetricsForDpi(32 /*SM_CXFRAME*/, (uint)(96 * dpi.DpiScaleX))
                         + GetSystemMetricsForDpi(92 /*SM_CXPADDEDBORDER*/, (uint)(96 * dpi.DpiScaleX));
                inset = px / dpi.DpiScaleX;
            }
            catch
            {
                // 기본값 사용
            }
            RootBorder.Padding = new Thickness(inset);
        }
        else
        {
            RootBorder.Padding = new Thickness(0);
        }
    }

    private void ToggleMaximize()
        => WindowState = WindowState == WindowState.Maximized ? WindowState.Normal : WindowState.Maximized;

    private void OnMinimize(object sender, RoutedEventArgs e) => WindowState = WindowState.Minimized;
    private void OnMaximize(object sender, RoutedEventArgs e) => ToggleMaximize();
    private void OnCloseWindow(object sender, RoutedEventArgs e) => Close();

    private void RestoreWindowBounds()
    {
        var s = AppSettings.Current;
        Width = Math.Max(s.WindowWidth, MinWidth);
        Height = Math.Max(s.WindowHeight, MinHeight);
        var virtualRect = new Rect(SystemParameters.VirtualScreenLeft, SystemParameters.VirtualScreenTop,
            SystemParameters.VirtualScreenWidth, SystemParameters.VirtualScreenHeight);
        if (!double.IsNaN(s.WindowLeft) && !double.IsNaN(s.WindowTop)
            && virtualRect.IntersectsWith(new Rect(s.WindowLeft, s.WindowTop, Width, Height)))
        {
            WindowStartupLocation = WindowStartupLocation.Manual;
            Left = s.WindowLeft;
            Top = s.WindowTop;
        }
        else
        {
            WindowStartupLocation = WindowStartupLocation.CenterScreen;
        }
        if (s.WindowMaximized) WindowState = WindowState.Maximized;
    }

    private void OnWindowClosing(object? sender, CancelEventArgs e)
    {
        if (TransferEngine.Instance.Active.Count > 0
            && !Dialogs.Confirm(this, "파일 작업이 진행 중입니다", "창을 닫으면 진행 중인 복사가 취소됩니다. 닫을까요?", "닫기"))
        {
            e.Cancel = true;
            return;
        }
        foreach (var op in TransferEngine.Instance.Active) op.Cancel();

        var s = AppSettings.Current;
        s.WindowMaximized = WindowState == WindowState.Maximized;
        var bounds = WindowState == WindowState.Normal ? new Rect(Left, Top, Width, Height) : RestoreBounds;
        s.WindowLeft = bounds.Left;
        s.WindowTop = bounds.Top;
        s.WindowWidth = bounds.Width;
        s.WindowHeight = bounds.Height;
        AppSettings.Save();
    }

    // ═════════════ 탭 ═════════════

    private void UpdateTabWidth()
    {
        var count = Math.Max(_vm.Tabs.Count, 1);
        var available = TitleBar.ActualWidth - 3 * 46 - 8 - 44 - 120; // 캡션 버튼, 새 탭 버튼, 창 끌 자리
        _vm.TabWidth = Math.Clamp(available / count, 80, 240);
    }

    private void OnNewTab(object sender, RoutedEventArgs e) => NewTab();

    private void NewTab(Location? location = null)
    {
        var index = _tab is null ? (int?)null : _vm.Tabs.IndexOf(_tab) + 1;
        _vm.NewTab(location ?? Location.Home, index);
    }

    private void OnCloseTab(object sender, RoutedEventArgs e)
    {
        if (sender is FrameworkElement { Tag: BrowserTab tab }) CloseTab(tab);
    }

    private void CloseTab(BrowserTab tab)
    {
        if (_vm.Tabs.Count <= 1)
        {
            Close();
            return;
        }
        _vm.CloseTab(tab);
    }

    private void OnTabMouseDown(object sender, MouseButtonEventArgs e)
    {
        if (e.ChangedButton != MouseButton.Middle) return;
        if (VisualTreeUtil.FindAncestor<ListBoxItem>(e.OriginalSource as DependencyObject)?.DataContext is BrowserTab tab)
        {
            CloseTab(tab);
            e.Handled = true;
        }
    }

    /// <summary>끌어 놓는 중에 탭 위에 머물면 그 탭으로 바뀝니다 (탐색기와 같음).</summary>
    private void OnTabDragOver(object sender, DragEventArgs e)
    {
        if (VisualTreeUtil.FindAncestor<ListBoxItem>(e.OriginalSource as DependencyObject)?.DataContext is BrowserTab tab)
            _vm.SelectedTab = tab;
        e.Effects = DragDropEffects.None;
        e.Handled = true;
    }

    private void OnViewModelPropertyChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (e.PropertyName == nameof(MainViewModel.SelectedTab))
            HookTab(_vm.SelectedTab);
    }

    private void HookTab(BrowserTab? tab)
    {
        if (_tab is not null)
        {
            _tab.PropertyChanged -= OnTabPropertyChanged;
            _tab.Navigated -= OnTabNavigated;
        }
        _tab = tab;
        if (tab is null) return;
        tab.PropertyChanged += OnTabPropertyChanged;
        tab.Navigated += OnTabNavigated;

        EndAddressEdit();
        ApplyViewMode();
        RestoreSelection();
        UpdateEmptyState();
        UpdateCommandStates();
        SyncNavSelection();
        SchedulePreview();
    }

    private void OnTabPropertyChanged(object? sender, PropertyChangedEventArgs e)
    {
        switch (e.PropertyName)
        {
            case nameof(BrowserTab.EffectiveViewMode):
            case nameof(BrowserTab.ViewMode):
                ApplyViewMode();
                break;
            case nameof(BrowserTab.Items):
                Dispatcher.BeginInvoke(DispatcherPriority.Loaded, () =>
                {
                    RestoreSelection();
                    UpdateEmptyState();
                    ScheduleThumbnails();
                });
                break;
            case nameof(BrowserTab.IsLoading):
                UpdateEmptyState();
                break;
            case nameof(BrowserTab.SelectedItems):
                UpdateCommandStates();
                SchedulePreview();
                break;
            case nameof(BrowserTab.Location):
                UpdateCommandStates();
                SyncNavSelection();
                break;
            case nameof(BrowserTab.SortField):
            case nameof(BrowserTab.SortDescending):
                UpdateColumnHeaders();
                break;
        }
    }

    private void OnTabNavigated(object? sender, EventArgs e)
    {
        UpdateCommandStates();
        UpdateColumnHeaders();
        SchedulePreview();
    }

    // ═════════════ 보기 방식 ═════════════

    private ListBox ActiveList => _tab?.EffectiveViewMode == ViewMode.Details ? DetailsList : IconList;

    private void ApplyViewMode()
    {
        if (_tab is null) return;
        var mode = _tab.EffectiveViewMode;
        var previous = DetailsList.Visibility == Visibility.Visible ? DetailsList : IconList;
        var selected = previous.SelectedItems.Cast<object>().ToList();

        if (mode == ViewMode.Details)
        {
            DetailsList.Visibility = Visibility.Visible;
            IconList.Visibility = Visibility.Collapsed;
        }
        else
        {
            DetailsList.Visibility = Visibility.Collapsed;
            IconList.Visibility = Visibility.Visible;

            var (template, panel, size) = mode switch
            {
                ViewMode.ExtraLargeIcons => ("LargeIconTemplate", "WrapHorizontal", 256.0),
                ViewMode.LargeIcons => ("LargeIconTemplate", "WrapHorizontal", 96.0),
                ViewMode.MediumIcons => ("MediumIconTemplate", "WrapHorizontal", 48.0),
                ViewMode.SmallIcons => ("SmallIconTemplate", "WrapHorizontal", 16.0),
                ViewMode.List => ("SmallIconTemplate", "WrapVertical", 16.0),
                _ => ("TileTemplate", "WrapHorizontal", 48.0),
            };
            IconList.Tag = size;
            IconList.ItemTemplate = (DataTemplate)FindResource(template);
            IconList.ItemsPanel = (ItemsPanelTemplate)FindResource(panel);
            var vertical = mode == ViewMode.List;
            ScrollViewer.SetHorizontalScrollBarVisibility(IconList, vertical ? ScrollBarVisibility.Auto : ScrollBarVisibility.Disabled);
            ScrollViewer.SetVerticalScrollBarVisibility(IconList, vertical ? ScrollBarVisibility.Disabled : ScrollBarVisibility.Auto);
        }

        var active = ActiveList;
        if (!ReferenceEquals(active, previous) && selected.Count > 0)
        {
            _syncingSelection = true;
            active.SelectedItems.Clear();
            foreach (var item in selected) active.SelectedItems.Add(item);
            _syncingSelection = false;
        }

        var activeBrush = TryFindResource("SubtleFillColorSecondaryBrush") as Brush;
        StatusDetailsButton.Background = mode == ViewMode.Details ? activeBrush : Brushes.Transparent;
        StatusIconsButton.Background = mode == ViewMode.LargeIcons ? activeBrush : Brushes.Transparent;
        UpdateColumnHeaders();
        ScheduleThumbnails();
    }

    private void SetViewMode(ViewMode mode)
    {
        if (_tab is null) return;
        _tab.ViewMode = mode;
        AppSettings.Save();
    }

    private static readonly ViewMode[] ZoomOrder =
    {
        ViewMode.Details, ViewMode.List, ViewMode.SmallIcons, ViewMode.MediumIcons, ViewMode.LargeIcons, ViewMode.ExtraLargeIcons,
    };

    /// <summary>Ctrl + 마우스 휠로 아이콘 크기 바꾸기.</summary>
    private void OnContentMouseWheel(object sender, MouseWheelEventArgs e)
    {
        if (Keyboard.Modifiers != ModifierKeys.Control || _tab is not { IsFolder: true }) return;
        e.Handled = true;
        var index = Array.IndexOf(ZoomOrder, _tab.ViewMode);
        if (index < 0) index = 3;
        index = Math.Clamp(index + (e.Delta > 0 ? 1 : -1), 0, ZoomOrder.Length - 1);
        SetViewMode(ZoomOrder[index]);
    }

    private void OnStatusDetails(object sender, RoutedEventArgs e) => SetViewMode(ViewMode.Details);
    private void OnStatusIcons(object sender, RoutedEventArgs e) => SetViewMode(ViewMode.LargeIcons);

    private void UpdateColumnHeaders()
    {
        if (DetailsList.View is not GridView grid || _tab is null) return;
        string[] titles = { "이름", "수정한 날짜", "유형", "크기" };
        SortField[] fields = { SortField.Name, SortField.Modified, SortField.Type, SortField.Size };
        for (var i = 0; i < grid.Columns.Count && i < titles.Length; i++)
        {
            var column = grid.Columns[i];
            var panel = new Grid { Tag = fields[i] };
            panel.Children.Add(new TextBlock { Text = titles[i], Margin = new Thickness(0, 4, 0, 0) });
            if (_tab.SortField == fields[i] && _tab.IsFolder)
            {
                panel.Children.Add(new TextBlock
                {
                    Text = _tab.SortDescending ? "" : "",
                    FontFamily = (FontFamily)FindResource("IconFont"),
                    FontSize = 8,
                    HorizontalAlignment = HorizontalAlignment.Center,
                    VerticalAlignment = VerticalAlignment.Top,
                    Margin = new Thickness(0, -6, 0, 0),
                });
            }
            column.Header = panel;
        }
    }

    private void OnColumnHeaderClick(object sender, RoutedEventArgs e)
    {
        if (e.OriginalSource is GridViewColumnHeader { Column.Header: Grid { Tag: SortField field } } && _tab is not null)
        {
            _tab.SetSort(field);
            AppSettings.Save();
        }
    }

    // ═════════════ 선택 ═════════════

    private void OnListSelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_syncingSelection || _tab is null || !ReferenceEquals(sender, ActiveList)) return;
        _tab.UpdateSelection(ActiveList.SelectedItems.Cast<FileItem>().ToList());
    }

    private void RestoreSelection()
    {
        if (_tab is null) return;
        var list = ActiveList;
        _syncingSelection = true;
        try
        {
            list.SelectedItems.Clear();
            FileItem? focus = null;
            foreach (var item in _tab.Items)
            {
                var select = item.IsSelectedHint
                             || (_tab.PendingSelectName is { } name && string.Equals(item.Name, name, StringComparison.OrdinalIgnoreCase))
                             || _tab.SelectedItems.Contains(item);
                if (!select) continue;
                list.SelectedItems.Add(item);
                focus ??= item;
                item.IsSelectedHint = false;
            }
            if (focus is not null) list.ScrollIntoView(focus);
        }
        finally
        {
            _syncingSelection = false;
        }

        _tab.UpdateSelection(list.SelectedItems.Cast<FileItem>().ToList());
        if (_tab.PendingRename && _tab.FocusedItem is { } renameTarget)
            Dispatcher.BeginInvoke(DispatcherPriority.Background, () => BeginRename(renameTarget));
        _tab.PendingSelectName = null;
        _tab.PendingRename = false;
    }

    private void SelectOnly(FileItem item)
    {
        var list = ActiveList;
        list.SelectedItems.Clear();
        list.SelectedItem = item;
        list.ScrollIntoView(item);
        FocusItem(item);
    }

    private void FocusItem(FileItem item)
    {
        if (ActiveList.ItemContainerGenerator.ContainerFromItem(item) is ListBoxItem container)
            container.Focus();
    }

    private void FocusList()
    {
        var list = ActiveList;
        var target = list.SelectedItem ?? (list.Items.Count > 0 ? list.Items[0] : null);
        if (target is not null && list.ItemContainerGenerator.ContainerFromItem(target) is ListBoxItem c) c.Focus();
        else list.Focus();
    }

    private IReadOnlyList<FileItem> Selection => _tab?.SelectedItems ?? Array.Empty<FileItem>();

    private IReadOnlyList<FileItem> SelectedFileSystemItems => Selection.Where(i => i.IsFileSystemItem).ToList();

    // ═════════════ 빈 폴더 안내 / 명령 사용 가능 여부 ═════════════

    private void UpdateEmptyState()
    {
        if (_tab is null) return;
        var empty = !_tab.IsLoading && _tab.Items.Count == 0 && !_tab.HasError;
        EmptyState.Visibility = empty ? Visibility.Visible : Visibility.Collapsed;
        if (!empty) return;

        if (_tab.IsSearching)
        {
            EmptyGlyph.Text = "";
            EmptyTitle.Text = "검색 결과와 일치하는 항목이 없습니다.";
            EmptyHint.Text = "";
        }
        else if (_tab.IsHome)
        {
            EmptyGlyph.Text = "";
            EmptyTitle.Text = "연결된 휴대폰이 없습니다";
            EmptyHint.Text = "USB 케이블로 휴대폰을 연결하고 잠금을 푼 다음, 알림에서 USB 사용 용도를 ‘파일 전송’으로 선택하세요.";
        }
        else
        {
            EmptyGlyph.Text = "";
            EmptyTitle.Text = "이 폴더는 비어 있습니다.";
            EmptyHint.Text = "";
        }
    }

    private void UpdateCommandStates()
    {
        var inFolder = _tab?.IsFolder == true;
        var fsSelection = SelectedFileSystemItems.Count > 0;
        NewButton.IsEnabled = inFolder;
        CutButton.IsEnabled = fsSelection;
        CopyButton.IsEnabled = fsSelection;
        PasteButton.IsEnabled = inFolder;
        RenameButton.IsEnabled = Selection.Count == 1 && Selection[0].IsFileSystemItem;
        DeleteButton.IsEnabled = fsSelection;
        DownloadButton.IsEnabled = fsSelection;
        UploadButton.IsEnabled = inFolder;
    }

    // ═════════════ 탐색 창 / 세부 정보 창 배치 ═════════════

    private void ApplyPaneLayout()
    {
        var s = AppSettings.Current;
        NavColumn.Width = s.ShowNavigationPane ? new GridLength(Math.Clamp(s.NavigationPaneWidth, 140, 500)) : new GridLength(0);
        NavTree.Visibility = s.ShowNavigationPane ? Visibility.Visible : Visibility.Collapsed;
        NavSplitter.Visibility = s.ShowNavigationPane ? Visibility.Visible : Visibility.Collapsed;

        DetailsColumn.Width = s.ShowDetailsPane ? new GridLength(Math.Clamp(s.DetailsPaneWidth, 220, 600)) : new GridLength(0);
        DetailsPane.Visibility = s.ShowDetailsPane ? Visibility.Visible : Visibility.Collapsed;
        DetailsSplitter.Visibility = s.ShowDetailsPane ? Visibility.Visible : Visibility.Collapsed;
        DetailsPaneButton.Background = s.ShowDetailsPane ? TryFindResource("SubtleFillColorSecondaryBrush") as Brush : Brushes.Transparent;
        if (s.ShowDetailsPane) SchedulePreview();
    }

    private void OnSplitterDragged(object sender, DragCompletedEventArgs e)
    {
        var s = AppSettings.Current;
        if (NavColumn.ActualWidth > 0) s.NavigationPaneWidth = NavColumn.ActualWidth;
        if (DetailsColumn.ActualWidth > 0) s.DetailsPaneWidth = DetailsColumn.ActualWidth;
    }

    private void OnToggleDetailsPane(object sender, RoutedEventArgs e) => ToggleDetailsPane();

    private void ToggleDetailsPane()
    {
        AppSettings.Current.ShowDetailsPane = !AppSettings.Current.ShowDetailsPane;
        ApplyPaneLayout();
        AppSettings.Save();
    }

    private void ToggleNavigationPane()
    {
        AppSettings.Current.ShowNavigationPane = !AppSettings.Current.ShowNavigationPane;
        ApplyPaneLayout();
        AppSettings.Save();
    }

    private void SchedulePreview()
    {
        if (!AppSettings.Current.ShowDetailsPane) return;
        UpdateDetailsText();
        _previewTimer.Stop();
        _previewTimer.Start();
    }

    private void UpdateDetailsText()
    {
        if (_tab is null) return;
        var props = new List<KeyValuePair<string, string>>();
        var selection = Selection;
        void Add(string key, string? value)
        {
            if (!string.IsNullOrEmpty(value)) props.Add(new(key, value));
        }

        if (selection.Count == 0)
        {
            DetailsName.Text = _tab.Title;
            DetailsType.Text = _tab.IsFolder ? "파일 폴더" : _tab.IsHome ? "장치" : "휴대용 장치";
            System.Windows.Data.BindingOperations.ClearBinding(PreviewImage, Image.SourceProperty);
            PreviewImage.Source = BrowserTab.IconFor(_tab.Location, IconSize.Jumbo);
            Add("항목", $"{_tab.Items.Count}개");
            if (DeviceManager.Instance.Find(_tab.Location.DeviceId) is { } device && _tab.Location.IsDeviceRoot)
            {
                Add("제조업체", device.Manufacturer);
                Add("모델", device.Model);
                Add("배터리", device.Battery is { } b ? $"{b}%" : null);
            }
        }
        else if (selection.Count == 1)
        {
            var item = selection[0];
            DetailsName.Text = item.Name;
            DetailsType.Text = item.TypeName;
            // 썸네일이 도착하면 저절로 바뀌도록 바인딩
            PreviewImage.SetBinding(Image.SourceProperty, new System.Windows.Data.Binding(nameof(FileItem.Image256)) { Source = item });
            if (item.IsFile) Add("크기", $"{Format.Size(item.Size)} ({Format.Bytes((long)item.Size)})");
            if (item.Storage is { } storage)
            {
                Add("전체 크기", Format.Size(storage.Total));
                Add("사용 가능한 공간", Format.Size(storage.Free));
            }
            if (item.IsDevice && item.Device is { } d)
            {
                Add("제조업체", d.Manufacturer);
                Add("모델", d.Model);
                Add("배터리", d.Battery is { } b ? $"{b}%" : null);
                Add("상태", d.Problem ?? "연결됨");
            }
            Add("수정한 날짜", Format.Date(item.Modified));
            Add("만든 날짜", Format.Date(item.Created));
            Add("위치", item.IsFileSystemItem ? LocationText(_tab.Location) : null);
        }
        else
        {
            DetailsName.Text = $"{selection.Count}개 항목 선택함";
            DetailsType.Text = "";
            System.Windows.Data.BindingOperations.ClearBinding(PreviewImage, Image.SourceProperty);
            PreviewImage.Source = ShellIcons.Stock(Interop_SIID_DOCUMENTS, IconSize.Jumbo) ?? ShellIcons.Folder(IconSize.Jumbo);
            var files = selection.Where(i => i.IsFile).ToList();
            Add("총 크기", files.Count > 0 ? Format.Size(files.Sum(i => (long)i.Size)) + (selection.Any(i => i.IsContainer) ? " (폴더 제외)" : "") : null);
            var dates = selection.Where(i => i.Modified is not null).Select(i => i.Modified!.Value).ToList();
            if (dates.Count > 0) Add("수정한 날짜", $"{Format.Date(dates.Min())} ~ {Format.Date(dates.Max())}");
        }

        DetailsProperties.ItemsSource = props;
    }

    private const int Interop_SIID_DOCUMENTS = 0; // SIID_DOCNOASSOC: 여러 항목 선택 시 기본 문서 아이콘

    private async Task LoadPreviewAsync()
    {
        _previewCts?.Cancel();
        if (!AppSettings.Current.ShowDetailsPane || Selection.Count != 1) return;
        var item = Selection[0];
        if (item.HasThumbnailSource) ThumbnailLoader.Instance.Request(item);
        if (!item.IsImage || item.Size == 0 || item.Size > 25 * 1024 * 1024 || item.Path is null) return;

        var cts = _previewCts = new CancellationTokenSource();
        var device = DeviceManager.Instance.Find(item.DeviceId);
        if (device is null) return;
        try
        {
            var bytes = await device.RunAsync(md =>
            {
                using var ms = new System.IO.MemoryStream();
                md.DownloadFile(item.Path, ms);
                return ms.ToArray();
            }, cts.Token);
            if (cts.IsCancellationRequested) return;
            var image = await Task.Run(() => ImageDecoder.Decode(bytes, 640), cts.Token);
            if (!cts.IsCancellationRequested && image is not null && Selection.Count == 1 && Selection[0] == item)
                PreviewImage.Source = image;
        }
        catch (Exception)
        {
            // 미리 보기 실패는 조용히 무시
        }
    }

    // ═════════════ 미리 보기(썸네일) ═════════════

    private void ScheduleThumbnails()
    {
        _thumbTimer.Stop();
        _thumbTimer.Start();
    }

    private void RequestVisibleThumbnails()
    {
        if (_tab is null || IconList.Visibility != Visibility.Visible) return;
        var mode = _tab.EffectiveViewMode;
        if (mode is ViewMode.SmallIcons or ViewMode.List) return;

        var viewport = new Rect(0, -IconList.ActualHeight * 0.5, IconList.ActualWidth, IconList.ActualHeight * 2);
        var visible = new List<FileItem>();
        foreach (var obj in IconList.Items)
        {
            if (obj is not FileItem { HasThumbnailSource: true, ThumbnailRequested: false } item) continue;
            if (IconList.ItemContainerGenerator.ContainerFromItem(item) is not ListBoxItem container || !container.IsVisible) continue;
            try
            {
                var bounds = container.TransformToAncestor(IconList).TransformBounds(new Rect(container.RenderSize));
                if (bounds.IntersectsWith(viewport)) visible.Add(item);
            }
            catch (InvalidOperationException)
            {
                // 화면에 아직 붙지 않은 항목
            }
        }

        // 나중에 요청한 것부터 처리하므로 아래쪽부터 요청해서 위쪽이 먼저 보이게
        for (var i = visible.Count - 1; i >= 0; i--)
            ThumbnailLoader.Instance.Request(visible[i]);
    }

    // ═════════════ 기기 연결/분리 ═════════════

    private async Task RefreshDevicesAsync()
    {
        await DeviceManager.Instance.RefreshAsync();
        _vm.RebuildNavigation();
        foreach (var tab in _vm.Tabs.Where(t => !t.IsFolder))
            await tab.RefreshAsync();
        UpdateEmptyState();
    }

    private void OnDeviceRemoved(object? sender, DeviceEntry device)
    {
        if (_vm.Clipboard?.Device == device) _vm.Clipboard = null;
        foreach (var tab in _vm.Tabs.Where(t => t.Location.DeviceId == device.Id).ToList())
        {
            _ = tab.NavigateAsync(Location.Home);
            tab.Error = $"‘{device.Name}’ 연결이 끊겼습니다.";
        }
    }

    private void ShowStatus(string text)
    {
        TransferStatus.Text = text;
        _statusTimer.Stop();
        _statusTimer.Start();
    }

    private static string LocationText(Location location)
    {
        var parts = new List<string> { "장치" };
        if (!location.IsHome)
        {
            var device = DeviceManager.Instance.Find(location.DeviceId);
            parts.Add(device?.Name ?? "기기");
            if (location.Path is { } path && device is not null)
            {
                var storage = device.Storages.FirstOrDefault(s => PathUtil.IsSameOrInside(path, s.RootPath));
                if (storage is not null)
                {
                    parts.Add(storage.Name);
                    var rest = path.TrimEnd('\\').Length > storage.RootPath.TrimEnd('\\').Length
                        ? path.TrimEnd('\\')[(storage.RootPath.TrimEnd('\\').Length + 1)..]
                        : "";
                    parts.AddRange(rest.Split('\\', StringSplitOptions.RemoveEmptyEntries));
                }
                else
                {
                    parts.AddRange(path.Split('\\', StringSplitOptions.RemoveEmptyEntries));
                }
            }
        }
        return string.Join("\\", parts);
    }
}
