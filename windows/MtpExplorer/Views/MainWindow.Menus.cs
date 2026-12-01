using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using System.Windows.Media;
using MtpExplorer.Models;

namespace MtpExplorer.Views;

public partial class MainWindow
{
    // ═════════════ 명령 모음 버튼 ═════════════

    private void OnCut(object sender, RoutedEventArgs e) => CopySelection(cut: true);
    private void OnCopy(object sender, RoutedEventArgs e) => CopySelection(cut: false);
    private void OnPaste(object sender, RoutedEventArgs e) => _ = PasteAsync();
    private void OnRename(object sender, RoutedEventArgs e)
    {
        if (Selection.Count == 1) BeginRename(Selection[0]);
    }
    private void OnDelete(object sender, RoutedEventArgs e) => _ = DeleteSelectionAsync();
    private void OnCopyToPc(object sender, RoutedEventArgs e) => _ = CopyToPcAsync();
    private void OnUploadFiles(object sender, RoutedEventArgs e) => _ = UploadFilesAsync(folders: false);

    private MenuItem MenuEntry(string header, string glyph, Action action, string? gesture = null, bool bold = false,
        bool enabled = true, bool isChecked = false)
    {
        var item = new MenuItem
        {
            Header = header,
            InputGestureText = gesture ?? "",
            IsEnabled = enabled,
            FontWeight = bold ? FontWeights.SemiBold : FontWeights.Normal,
            Icon = isChecked
                ? GlyphIcon("") // 점(라디오) 표시
                : string.IsNullOrEmpty(glyph) ? null : GlyphIcon(glyph),
        };
        item.Click += (_, _) => action();
        return item;
    }

    private TextBlock GlyphIcon(string glyph) => new()
    {
        Text = glyph,
        FontFamily = (FontFamily)FindResource("IconFont"),
        FontSize = 16,
        HorizontalAlignment = HorizontalAlignment.Center,
        VerticalAlignment = VerticalAlignment.Center,
    };

    private static void OpenBelow(ContextMenu menu, UIElement anchor)
    {
        menu.PlacementTarget = anchor;
        menu.Placement = PlacementMode.Bottom;
        menu.IsOpen = true;
    }

    private void OnNewMenu(object sender, RoutedEventArgs e)
    {
        var menu = new ContextMenu();
        menu.Items.Add(MenuEntry("폴더", "", () => _ = NewFolderAsync(), "Ctrl+Shift+N", enabled: _tab?.IsFolder == true));
        OpenBelow(menu, (UIElement)sender);
    }

    private void OnSortMenu(object sender, RoutedEventArgs e) => OpenBelow(BuildSortMenu(), (UIElement)sender);

    private void OnViewMenu(object sender, RoutedEventArgs e) => OpenBelow(BuildViewMenu(), (UIElement)sender);

    private ContextMenu BuildSortMenu()
    {
        var menu = new ContextMenu();
        foreach (var item in SortItems()) menu.Items.Add(item);
        return menu;
    }

    private IEnumerable<object> SortItems()
    {
        var field = _tab?.SortField ?? SortField.Name;
        var desc = _tab?.SortDescending ?? false;
        (string, SortField)[] fields =
        {
            ("이름", SortField.Name), ("수정한 날짜", SortField.Modified), ("유형", SortField.Type), ("크기", SortField.Size),
        };
        foreach (var (title, f) in fields)
        {
            var target = f;
            yield return MenuEntry(title, "", () => { _tab?.SetSort(target, _tab.SortDescending); AppSettings.Save(); },
                isChecked: field == f, enabled: _tab?.IsFolder == true);
        }
        yield return new Separator();
        yield return MenuEntry("오름차순", "", () => { _tab?.SetSort(_tab.SortField, false); AppSettings.Save(); },
            isChecked: !desc, enabled: _tab?.IsFolder == true);
        yield return MenuEntry("내림차순", "", () => { _tab?.SetSort(_tab.SortField, true); AppSettings.Save(); },
            isChecked: desc, enabled: _tab?.IsFolder == true);
    }

    private ContextMenu BuildViewMenu()
    {
        var menu = new ContextMenu();
        foreach (var item in ViewItems(includePanes: true)) menu.Items.Add(item);
        return menu;
    }

    private IEnumerable<object> ViewItems(bool includePanes)
    {
        var current = _tab?.ViewMode ?? ViewMode.Details;
        (string, string, ViewMode, string)[] modes =
        {
            ("아주 큰 아이콘", "", ViewMode.ExtraLargeIcons, "Ctrl+Shift+1"),
            ("큰 아이콘", "", ViewMode.LargeIcons, "Ctrl+Shift+2"),
            ("보통 아이콘", "", ViewMode.MediumIcons, "Ctrl+Shift+3"),
            ("작은 아이콘", "", ViewMode.SmallIcons, "Ctrl+Shift+4"),
            ("목록", "", ViewMode.List, "Ctrl+Shift+5"),
            ("자세히", "", ViewMode.Details, "Ctrl+Shift+6"),
            ("타일", "", ViewMode.Tiles, "Ctrl+Shift+7"),
        };
        foreach (var (title, glyph, mode, gesture) in modes)
        {
            var target = mode;
            var entry = MenuEntry(title, glyph, () => SetViewMode(target), gesture);
            if (current == mode) entry.FontWeight = FontWeights.SemiBold;
            entry.IsCheckable = false;
            yield return entry;
        }

        if (!includePanes) yield break;
        yield return new Separator();
        var show = new MenuItem { Header = "표시", Icon = GlyphIcon("") };
        show.Items.Add(CheckEntry("탐색 창", AppSettings.Current.ShowNavigationPane, ToggleNavigationPane, "Ctrl+Shift+E"));
        show.Items.Add(CheckEntry("세부 정보 창", AppSettings.Current.ShowDetailsPane, ToggleDetailsPane, "Alt+Shift+P"));
        show.Items.Add(new Separator());
        show.Items.Add(CheckEntry("숨긴 항목", AppSettings.Current.ShowHidden, () =>
        {
            AppSettings.Current.ShowHidden = !AppSettings.Current.ShowHidden;
            AppSettings.Save();
            _ = RefreshCurrentAsync();
        }));
        yield return show;
    }

    private static MenuItem CheckEntry(string header, bool isChecked, Action toggle, string? gesture = null)
    {
        var item = new MenuItem { Header = header, IsCheckable = true, IsChecked = isChecked, InputGestureText = gesture ?? "" };
        item.Click += (_, _) => toggle();
        return item;
    }

    private void OnMoreMenu(object sender, RoutedEventArgs e)
    {
        var inFolder = _tab?.IsFolder == true;
        var hasSelection = SelectedFileSystemItems.Count > 0;
        var menu = new ContextMenu();
        menu.Items.Add(MenuEntry("모두 선택", "", SelectAll, "Ctrl+A"));
        menu.Items.Add(MenuEntry("선택 안 함", "", SelectNone));
        menu.Items.Add(MenuEntry("선택 영역 반전", "", InvertSelection));
        menu.Items.Add(new Separator());
        menu.Items.Add(MenuEntry("PC로 복사...", "", () => _ = CopyToPcAsync(), "Ctrl+Shift+S", enabled: hasSelection));
        menu.Items.Add(MenuEntry("PC에서 파일 올리기...", "", () => _ = UploadFilesAsync(false), "Ctrl+U", enabled: inFolder));
        menu.Items.Add(MenuEntry("PC에서 폴더 올리기...", "", () => _ = UploadFilesAsync(true), enabled: inFolder));
        menu.Items.Add(new Separator());
        menu.Items.Add(MenuEntry("빠른 액세스에 고정", "", PinSelection, enabled: inFolder || Selection.Any(i => i.IsFolder || i.IsStorage)));
        menu.Items.Add(MenuEntry("경로 복사", "", CopyPath, "Ctrl+Shift+C"));
        menu.Items.Add(MenuEntry("속성", "", ShowProperties, "Alt+Enter"));
        OpenBelow(menu, (UIElement)sender);
    }

    // ═════════════ 오른쪽 클릭 메뉴 ═════════════

    private void OnContentRightClick(object sender, MouseButtonEventArgs e)
    {
        var source = e.OriginalSource as DependencyObject;
        if (VisualTreeUtil.FindAncestor<ScrollBar>(source) is not null
            || VisualTreeUtil.FindAncestor<GridViewColumnHeader>(source) is not null
            || VisualTreeUtil.FindAncestor<TextBox>(source) is not null)
            return;

        var container = VisualTreeUtil.FindAncestor<ListBoxItem>(source);
        var item = container?.DataContext as FileItem;
        if (item is null) ActiveList.UnselectAll();
        else if (!container!.IsSelected) SelectOnly(item);
        e.Handled = true;
        ShowContentMenu(item, atMouse: true);
    }

    private void ShowContentMenu(FileItem? item, bool atMouse)
    {
        var menu = item is null ? BuildBackgroundMenu() : BuildItemMenu(item);
        menu.PlacementTarget = ActiveList;
        menu.Placement = atMouse ? PlacementMode.MousePoint : PlacementMode.Center;
        menu.IsOpen = true;
    }

    /// <summary>Windows 11처럼 맨 위에 잘라내기·복사·이름 바꾸기·삭제 아이콘 줄.</summary>
    private object QuickActionRow(ContextMenu menu, bool enabled)
    {
        var row = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(-4, 0, 0, 0) };
        void Add(string glyph, string tip, Action action, bool on)
        {
            var b = new Button
            {
                Style = (Style)FindResource("MenuIconButton"),
                Content = glyph,
                ToolTip = tip,
                IsEnabled = on,
            };
            System.Windows.Automation.AutomationProperties.SetName(b, tip);
            b.Click += (_, _) =>
            {
                menu.IsOpen = false;
                action();
            };
            row.Children.Add(b);
        }
        Add("", "잘라내기 (Ctrl+X)", () => CopySelection(true), enabled);
        Add("", "복사 (Ctrl+C)", () => CopySelection(false), enabled);
        Add("", "이름 바꾸기 (F2)", () => { if (Selection.Count == 1) BeginRename(Selection[0]); }, enabled && Selection.Count == 1);
        Add("", "삭제 (Delete)", () => _ = DeleteSelectionAsync(), enabled);

        return new MenuItem
        {
            Header = row,
            StaysOpenOnClick = true,
            Focusable = false,
            Padding = new Thickness(0, 2, 0, 2),
        };
    }

    private ContextMenu BuildItemMenu(FileItem item)
    {
        var menu = new ContextMenu();
        var selection = Selection.Count > 0 ? Selection : new[] { item };
        var fileSystem = selection.All(i => i.IsFileSystemItem);

        if (fileSystem)
        {
            menu.Items.Add(QuickActionRow(menu, true));
            menu.Items.Add(new Separator());
        }

        menu.Items.Add(MenuEntry("열기", item.IsContainer ? "" : "", () => OpenItems(selection), "Enter", bold: true));
        if (item.IsContainer)
            menu.Items.Add(MenuEntry("새 탭에서 열기", "", () => OpenItems(selection, newTab: true)));

        if (item.IsFolder || item.IsStorage)
        {
            var location = LocationOf(item);
            menu.Items.Add(_vm.IsPinned(location)
                ? MenuEntry("빠른 액세스에서 고정 해제", "", () => _vm.Unpin(location))
                : MenuEntry("빠른 액세스에 고정", "", PinSelection));
        }

        if (fileSystem)
        {
            menu.Items.Add(new Separator());
            menu.Items.Add(MenuEntry("PC로 복사...", "", () => _ = CopyToPcAsync(selection), "Ctrl+Shift+S"));
            if (item.IsFolder && selection.Count == 1)
            {
                var into = LocationOf(item);
                menu.Items.Add(MenuEntry("이 폴더에 붙여넣기", "", () => _ = PasteAsync(into, item.Name)));
            }
            menu.Items.Add(MenuEntry("경로 복사", "", CopyPath, "Ctrl+Shift+C"));
        }

        menu.Items.Add(new Separator());
        menu.Items.Add(MenuEntry("속성", "", ShowProperties, "Alt+Enter"));
        return menu;
    }

    private ContextMenu BuildBackgroundMenu()
    {
        var inFolder = _tab?.IsFolder == true;
        var menu = new ContextMenu();

        var view = new MenuItem { Header = "보기", Icon = GlyphIcon("") };
        foreach (var entry in ViewItems(includePanes: false)) view.Items.Add(entry);
        menu.Items.Add(view);

        var sort = new MenuItem { Header = "정렬 기준", Icon = GlyphIcon(""), IsEnabled = inFolder };
        foreach (var entry in SortItems()) sort.Items.Add(entry);
        menu.Items.Add(sort);

        menu.Items.Add(MenuEntry("새로 고침", "", () => _ = RefreshCurrentAsync(), "F5"));
        menu.Items.Add(new Separator());
        menu.Items.Add(MenuEntry("붙여넣기", "", () => _ = PasteAsync(), "Ctrl+V", enabled: inFolder));

        var newMenu = new MenuItem { Header = "새로 만들기", Icon = GlyphIcon(""), IsEnabled = inFolder };
        newMenu.Items.Add(MenuEntry("폴더", "", () => _ = NewFolderAsync(), "Ctrl+Shift+N"));
        menu.Items.Add(newMenu);

        menu.Items.Add(MenuEntry("PC에서 파일 올리기...", "", () => _ = UploadFilesAsync(false), "Ctrl+U", enabled: inFolder));
        menu.Items.Add(new Separator());
        if (inFolder && _tab is not null)
        {
            var here = _tab.Location;
            menu.Items.Add(_vm.IsPinned(here)
                ? MenuEntry("빠른 액세스에서 고정 해제", "", () => _vm.Unpin(here))
                : MenuEntry("빠른 액세스에 고정", "", () => _vm.Pin(here, _tab.Title)));
        }
        menu.Items.Add(MenuEntry("속성", "", ShowProperties, "Alt+Enter", enabled: _tab?.IsHome == false));
        return menu;
    }
}
