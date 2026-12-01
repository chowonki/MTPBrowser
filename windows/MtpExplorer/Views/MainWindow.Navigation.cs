using System.Diagnostics;
using System.IO;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using System.Windows.Media;
using MtpExplorer.Interop;
using MtpExplorer.Models;
using MtpExplorer.Services;
using MtpExplorer.ViewModels;

namespace MtpExplorer.Views;

public partial class MainWindow
{
    private bool _suppressNavSelection;

    private Task Navigate(Location location) => _tab?.NavigateAsync(location) ?? Task.CompletedTask;

    private void OnBack(object sender, RoutedEventArgs e) => _ = _tab?.GoBackAsync();
    private void OnForward(object sender, RoutedEventArgs e) => _ = _tab?.GoForwardAsync();
    private void OnUp(object sender, RoutedEventArgs e) => _ = _tab?.GoUpAsync();
    private void OnRefresh(object sender, RoutedEventArgs e) => _ = RefreshCurrentAsync();

    private async Task RefreshCurrentAsync()
    {
        if (_tab is null) return;
        if (!_tab.IsFolder) await RefreshDevicesAsync();
        else await _tab.RefreshAsync();
    }

    private void OnDismissError(object sender, RoutedEventArgs e)
    {
        if (_tab is not null) _tab.Error = null;
    }

    private void OnRetry(object sender, RoutedEventArgs e) => _ = RefreshCurrentAsync();

    /// <summary>뒤로/앞으로 버튼을 오른쪽 클릭하면 최근 위치 목록.</summary>
    private void OnHistoryMenu(object sender, MouseButtonEventArgs e)
    {
        if (_tab is null) return;
        var back = ReferenceEquals(sender, BackButton);
        var history = (back ? _tab.BackHistory : _tab.ForwardHistory).Take(12).ToList();
        if (history.Count == 0) return;

        var menu = new ContextMenu { PlacementTarget = (UIElement)sender, Placement = PlacementMode.Bottom };
        foreach (var location in history)
        {
            var target = location;
            var item = new MenuItem
            {
                Header = BrowserTab.TitleFor(location),
                Icon = new Image { Source = BrowserTab.IconFor(location, IconSize.Small), Width = 16, Height = 16 },
            };
            item.Click += (_, _) => _ = _tab.GoToHistoryAsync(target, back);
            menu.Items.Add(item);
        }
        menu.IsOpen = true;
        e.Handled = true;
    }

    // ═════════════ 주소 표시줄 ═════════════

    private void OnBreadcrumbClick(object sender, RoutedEventArgs e)
    {
        if (sender is FrameworkElement { Tag: Breadcrumb crumb }) _ = Navigate(crumb.Location);
    }

    private void OnRootChevron(object sender, RoutedEventArgs e)
        => ShowSubfolderMenu((UIElement)sender, Location.Home);

    private void OnBreadcrumbChevron(object sender, RoutedEventArgs e)
    {
        if (sender is FrameworkElement { Tag: Breadcrumb crumb }) ShowSubfolderMenu((UIElement)sender, crumb.Location);
    }

    /// <summary>경로 조각 옆 › 를 누르면 그 안의 폴더 목록이 나옵니다.</summary>
    private async void ShowSubfolderMenu(UIElement anchor, Location location)
    {
        var menu = new ContextMenu { PlacementTarget = anchor, Placement = PlacementMode.Bottom, MaxHeight = 480 };
        var loading = new MenuItem { Header = "불러오는 중...", IsEnabled = false };
        menu.Items.Add(loading);
        menu.IsOpen = true;

        List<(string Title, Location Target, ImageSource? Icon)> entries = new();
        try
        {
            if (location.IsHome)
            {
                entries.AddRange(DeviceManager.Instance.Devices.Select(d =>
                    (d.Name, Location.Device(d.Id), ShellIcons.Stock(d.StockIconId, IconSize.Small))));
            }
            else if (location.IsDeviceRoot)
            {
                var device = DeviceManager.Instance.Find(location.DeviceId);
                if (device is not null)
                    entries.AddRange(device.Storages.Select(s => (s.Name, Location.Folder(device.Id, s.RootPath),
                        ShellIcons.Stock(s.Removable ? ShellIcons.SIID_DRIVEREMOVE : ShellIcons.SIID_DRIVEFIXED, IconSize.Small))));
            }
            else if (DeviceManager.Instance.Find(location.DeviceId) is { } device)
            {
                var path = location.Path!;
                var folders = await device.RunAsync(md => md.GetDirectoryInfo(path).EnumerateDirectories()
                    .Select(d => (d.Name, d.FullName)).ToList());
                folders.Sort((a, b) => NaturalStringComparer.Instance.Compare(a.Name, b.Name));
                entries.AddRange(folders.Select(f => (f.Name, Location.Folder(device.Id, f.FullName), ShellIcons.Folder(IconSize.Small))));
            }
        }
        catch (Exception ex)
        {
            loading.Header = BrowserTab.DescribeError(ex);
            return;
        }

        menu.Items.Clear();
        if (entries.Count == 0)
            menu.Items.Add(new MenuItem { Header = "하위 폴더 없음", IsEnabled = false });
        foreach (var entry in entries)
        {
            var target = entry.Target;
            var item = new MenuItem
            {
                Header = entry.Title,
                Icon = new Image { Source = entry.Icon, Width = 16, Height = 16 },
                FontWeight = _tab?.Location.Equals(target) == true ? FontWeights.SemiBold : FontWeights.Normal,
            };
            item.Click += (_, _) => _ = Navigate(target);
            menu.Items.Add(item);
        }
    }

    private void OnAddressBackgroundClick(object sender, MouseButtonEventArgs e)
    {
        // 버튼(경로 조각) 위가 아닌 빈 곳을 누르면 경로를 직접 입력
        if (VisualTreeUtil.FindAncestor<ButtonBase>(e.OriginalSource as DependencyObject) is not null) return;
        BeginAddressEdit();
    }

    private void BeginAddressEdit()
    {
        if (_tab is null) return;
        AddressEdit.Text = LocationText(_tab.Location);
        AddressEdit.Visibility = Visibility.Visible;
        BreadcrumbPanel.Visibility = Visibility.Hidden;
        AddressEdit.Focus();
        AddressEdit.SelectAll();
    }

    private void EndAddressEdit()
    {
        AddressEdit.Visibility = Visibility.Collapsed;
        BreadcrumbPanel.Visibility = Visibility.Visible;
    }

    private void OnAddressLostFocus(object sender, KeyboardFocusChangedEventArgs e) => EndAddressEdit();

    private async void OnAddressKeyDown(object sender, KeyEventArgs e)
    {
        if (e.Key == Key.Escape)
        {
            EndAddressEdit();
            FocusList();
            e.Handled = true;
        }
        else if (e.Key == Key.Enter)
        {
            e.Handled = true;
            var text = AddressEdit.Text.Trim();
            EndAddressEdit();
            await NavigateToTypedAddressAsync(text);
        }
    }

    /// <summary>"장치\Galaxy S24\내장 메모리\DCIM" 같은 입력을 해석합니다. PC 경로는 Windows 탐색기로 엽니다.</summary>
    private async Task NavigateToTypedAddressAsync(string text)
    {
        if (string.IsNullOrWhiteSpace(text)) return;

        if (text.Length >= 2 && (text[1] == ':' || text.StartsWith(@"\\")) && (Directory.Exists(text) || File.Exists(text)))
        {
            Process.Start(new ProcessStartInfo("explorer.exe", $"\"{text}\"") { UseShellExecute = true });
            return;
        }

        var parts = text.Split(new[] { '\\', '/', '›', '>' }, StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries).ToList();
        if (parts.Count > 0 && (parts[0] == "장치" || parts[0].Equals("devices", StringComparison.OrdinalIgnoreCase)))
            parts.RemoveAt(0);
        if (parts.Count == 0)
        {
            await Navigate(Location.Home);
            return;
        }

        var device = DeviceManager.Instance.Devices.FirstOrDefault(d => string.Equals(d.Name, parts[0], StringComparison.CurrentCultureIgnoreCase));
        if (device is null)
        {
            Dialogs.Error(this, "MTP 탐색기", $"‘{text}’을(를) 찾을 수 없습니다. 철자를 확인하고 다시 시도하세요.");
            return;
        }
        if (parts.Count == 1)
        {
            await Navigate(Location.Device(device.Id));
            return;
        }

        var storage = device.Storages.FirstOrDefault(s => string.Equals(s.Name, parts[1], StringComparison.CurrentCultureIgnoreCase));
        var path = storage is not null
            ? string.Join('\\', new[] { storage.RootPath.TrimEnd('\\') }.Concat(parts.Skip(2)))
            : "\\" + string.Join('\\', parts.Skip(1));

        bool exists;
        try
        {
            exists = await device.RunAsync(md => md.DirectoryExists(path));
        }
        catch
        {
            exists = false;
        }

        if (!exists)
        {
            Dialogs.Error(this, "MTP 탐색기", $"‘{text}’을(를) 찾을 수 없습니다. 철자를 확인하고 다시 시도하세요.");
            return;
        }
        await Navigate(Location.Folder(device.Id, path));
    }

    private void OnSearchKeyDown(object sender, KeyEventArgs e)
    {
        if (e.Key == Key.Escape)
        {
            SearchBox.Text = "";
            FocusList();
            e.Handled = true;
        }
        else if (e.Key is Key.Enter or Key.Down)
        {
            FocusList();
            e.Handled = true;
        }
    }

    // ═════════════ 탐색 창 ═════════════

    private void OnNavSelected(object sender, RoutedPropertyChangedEventArgs<object> e)
    {
        if (_suppressNavSelection || e.NewValue is not NavNode node || node.Location is null) return;
        if (_tab is not null && _tab.Location.Equals(node.Location)) return;
        _ = Navigate(node.Location);
    }

    /// <summary>현재 위치에 해당하는 탐색 창 항목을 강조합니다.</summary>
    private void SyncNavSelection()
    {
        if (_tab is null) return;
        var target = FindNavNode(_vm.NavRoots, _tab.Location);
        _suppressNavSelection = true;
        try
        {
            ClearNavSelection(_vm.NavRoots);
            if (target is not null) target.IsSelected = true;
        }
        finally
        {
            _suppressNavSelection = false;
        }
    }

    private static void ClearNavSelection(IEnumerable<NavNode> nodes)
    {
        foreach (var n in nodes)
        {
            n.IsSelected = false;
            ClearNavSelection(n.Children);
        }
    }

    private static NavNode? FindNavNode(IEnumerable<NavNode> nodes, Location location)
    {
        foreach (var n in nodes)
        {
            if (n.Kind != NavKind.Placeholder && n.Kind != NavKind.QuickAccess && n.Location?.Equals(location) == true) return n;
            if (n.Kind == NavKind.QuickAccess) continue; // 고정 항목보다 장치 트리 쪽을 우선
            var found = FindNavNode(n.Children, location);
            if (found is not null) return found;
        }
        return null;
    }

    private void OnNavRightClick(object sender, MouseButtonEventArgs e)
    {
        var tvi = VisualTreeUtil.FindAncestor<TreeViewItem>(e.OriginalSource as DependencyObject);
        if (tvi?.DataContext is not NavNode node || node.Location is null) return;
        e.Handled = true;

        var menu = new ContextMenu { PlacementTarget = tvi, Placement = PlacementMode.MousePoint };
        menu.Items.Add(MenuEntry("열기", "", () => _ = Navigate(node.Location), bold: true));
        menu.Items.Add(MenuEntry("새 탭에서 열기", "", () => NewTab(node.Location)));
        if (node.Kind == NavKind.Pinned)
        {
            menu.Items.Add(new Separator());
            menu.Items.Add(MenuEntry("빠른 액세스에서 고정 해제", "", () => _vm.Unpin(node.Location)));
        }
        else if (node.Location.IsFolder)
        {
            menu.Items.Add(new Separator());
            if (_vm.IsPinned(node.Location))
                menu.Items.Add(MenuEntry("빠른 액세스에서 고정 해제", "", () => _vm.Unpin(node.Location)));
            else
                menu.Items.Add(MenuEntry("빠른 액세스에 고정", "", () => _vm.Pin(node.Location, node.Title)));
            if (node.Kind is NavKind.Folder or NavKind.Storage)
                menu.Items.Add(MenuEntry("새로 고침", "", () => _ = node.LoadChildrenAsync(force: true)));
        }
        menu.IsOpen = true;
    }

    private void OnNavDragOver(object sender, DragEventArgs e)
    {
        var node = (VisualTreeUtil.FindAncestor<TreeViewItem>(e.OriginalSource as DependencyObject))?.DataContext as NavNode;
        e.Effects = node?.Location is { IsFolder: true } target ? DropEffectFor(e, target) : DragDropEffects.None;
        e.Handled = true;
    }

    private void OnNavDrop(object sender, DragEventArgs e)
    {
        var node = (VisualTreeUtil.FindAncestor<TreeViewItem>(e.OriginalSource as DependencyObject))?.DataContext as NavNode;
        if (node?.Location is { IsFolder: true } target)
        {
            e.Handled = true;
            _ = DropOnLocationAsync(e, target, node.Title);
        }
    }

    private void OnBreadcrumbDragOver(object sender, DragEventArgs e)
    {
        e.Effects = sender is FrameworkElement { Tag: Breadcrumb { Location.IsFolder: true } crumb }
            ? DropEffectFor(e, crumb.Location)
            : DragDropEffects.None;
        e.Handled = true;
    }

    private void OnBreadcrumbDrop(object sender, DragEventArgs e)
    {
        if (sender is FrameworkElement { Tag: Breadcrumb { Location.IsFolder: true } crumb })
        {
            e.Handled = true;
            _ = DropOnLocationAsync(e, crumb.Location, crumb.Title);
        }
    }
}
