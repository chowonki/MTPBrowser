using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using MtpExplorer.Models;

namespace MtpExplorer.Views;

public partial class MainWindow
{
    // ═════════════ 단축키 ═════════════

    private void OnWindowKeyDown(object sender, KeyEventArgs e)
    {
        // 한글 입력 상태에서도 단축키가 동작하도록 IME가 처리한 키를 풀어 봅니다.
        var key = e.Key switch
        {
            Key.System => e.SystemKey,
            Key.ImeProcessed => e.ImeProcessedKey,
            _ => e.Key,
        };
        var mods = Keyboard.Modifiers;
        var ctrl = mods.HasFlag(ModifierKeys.Control);
        var shift = mods.HasFlag(ModifierKeys.Shift);
        var alt = mods.HasFlag(ModifierKeys.Alt);
        var inText = Keyboard.FocusedElement is TextBox;

        bool Handle(Action action)
        {
            action();
            e.Handled = true;
            return true;
        }

        // ── 어디서나 ──
        if (alt && !ctrl && key == Key.Left) { Handle(() => _ = _tab?.GoBackAsync()); return; }
        if (alt && !ctrl && key == Key.Right) { Handle(() => _ = _tab?.GoForwardAsync()); return; }
        if (alt && !ctrl && key == Key.Up) { Handle(() => _ = _tab?.GoUpAsync()); return; }
        if (key == Key.BrowserBack) { Handle(() => _ = _tab?.GoBackAsync()); return; }
        if (key == Key.BrowserForward) { Handle(() => _ = _tab?.GoForwardAsync()); return; }
        if (key == Key.F5 || (ctrl && key == Key.R)) { Handle(() => _ = RefreshCurrentAsync()); return; }
        if (ctrl && key == Key.T) { Handle(() => NewTab()); return; }
        if (ctrl && key == Key.W) { Handle(() => { if (_tab is not null) CloseTab(_tab); }); return; }
        if (ctrl && key == Key.Tab) { Handle(() => CycleTab(shift ? -1 : 1)); return; }
        if (ctrl && !shift && key >= Key.D1 && key <= Key.D9)
        {
            Handle(() =>
            {
                var index = key == Key.D9 ? _vm.Tabs.Count - 1 : key - Key.D1;
                if (index >= 0 && index < _vm.Tabs.Count) _vm.SelectedTab = _vm.Tabs[index];
            });
            return;
        }
        if ((ctrl && key == Key.L) || (alt && key == Key.D) || key == Key.F4) { Handle(BeginAddressEdit); return; }
        if ((ctrl && (key == Key.F || key == Key.E)) || key == Key.F3) { Handle(() => { SearchBox.Focus(); SearchBox.SelectAll(); }); return; }
        if (ctrl && shift && key == Key.N) { Handle(() => _ = NewFolderAsync()); return; }
        if (alt && shift && key == Key.P) { Handle(ToggleDetailsPane); return; }
        if (alt && !shift && key == Key.P) { Handle(ToggleDetailsPane); return; }
        if (ctrl && shift && key == Key.E) { Handle(ToggleNavigationPane); return; }
        if (ctrl && shift && key >= Key.D1 && key <= Key.D7)
        {
            ViewMode[] modes =
            {
                ViewMode.ExtraLargeIcons, ViewMode.LargeIcons, ViewMode.MediumIcons, ViewMode.SmallIcons,
                ViewMode.List, ViewMode.Details, ViewMode.Tiles,
            };
            Handle(() => SetViewMode(modes[key - Key.D1]));
            return;
        }

        if (inText) return;

        if (key == Key.Back && !alt) { Handle(() => _ = _tab?.GoBackAsync()); return; }
        if (ctrl && key == Key.V) { Handle(() => _ = PasteAsync()); return; }
        if (ctrl && key == Key.U) { Handle(() => _ = UploadFilesAsync(folders: false)); return; }

        // ── 아래는 파일 목록에 포커스가 있을 때만 (탐색 창에서 Delete 등을 눌러 목록 항목이 지워지지 않게) ──
        if (!ContentHost.IsKeyboardFocusWithin && Keyboard.FocusedElement is not null && !ReferenceEquals(Keyboard.FocusedElement, this))
            return;

        if (key == Key.Enter && alt) { Handle(ShowProperties); return; }
        if (key == Key.Enter) { Handle(() => OpenItems(Selection, newTab: ctrl)); return; }
        if (key == Key.F2) { Handle(() => { if (Selection.Count == 1) BeginRename(Selection[0]); }); return; }
        if (key == Key.Delete) { Handle(() => _ = DeleteSelectionAsync()); return; }
        if (ctrl && key == Key.A) { Handle(SelectAll); return; }
        if (ctrl && shift && key == Key.C) { Handle(CopyPath); return; }
        if (ctrl && key == Key.C) { Handle(() => CopySelection(cut: false)); return; }
        if (ctrl && key == Key.X) { Handle(() => CopySelection(cut: true)); return; }
        if (ctrl && shift && key == Key.S) { Handle(() => _ = CopyToPcAsync()); return; }
        if (key == Key.Escape)
        {
            Handle(() =>
            {
                if (_vm.Clipboard is { Cut: true }) _vm.Clipboard = null;
                else SelectNone();
            });
            return;
        }
        if (key == Key.Apps || (shift && key == Key.F10))
        {
            Handle(() => ShowContentMenu(Selection.Count > 0 ? Selection[0] : null, atMouse: false));
        }
    }

    private void CycleTab(int delta)
    {
        if (_vm.Tabs.Count < 2 || _tab is null) return;
        var index = (_vm.Tabs.IndexOf(_tab) + delta + _vm.Tabs.Count) % _vm.Tabs.Count;
        _vm.SelectedTab = _vm.Tabs[index];
    }

    /// <summary>마우스 뒤로/앞으로 버튼.</summary>
    private void OnWindowMouseDown(object sender, MouseButtonEventArgs e)
    {
        if (e.ChangedButton == MouseButton.XButton1)
        {
            _ = _tab?.GoBackAsync();
            e.Handled = true;
        }
        else if (e.ChangedButton == MouseButton.XButton2)
        {
            _ = _tab?.GoForwardAsync();
            e.Handled = true;
        }
    }

    // ═════════════ 목록 마우스: 두 번 클릭, 끌기, 사각형 선택 ═════════════

    private Point _pressPoint;
    private FileItem? _pressItem;
    private bool _pressDeferredSelect;
    private bool _marqueeActive;
    private ListBox? _marqueeList;
    private HashSet<object>? _marqueeBase;

    private void HookListInput(ListBox list)
    {
        list.PreviewMouseLeftButtonDown += OnListMouseDown;
        list.PreviewMouseMove += OnListMouseMove;
        list.PreviewMouseLeftButtonUp += OnListMouseUp;
        list.PreviewMouseDown += OnListMiddleClick;
        list.LostMouseCapture += (_, _) => EndMarquee();
        ContentHost.DragLeave += (_, _) => SetDropHighlight(null);
    }

    private void OnListMiddleClick(object sender, MouseButtonEventArgs e)
    {
        if (e.ChangedButton != MouseButton.Middle) return;
        if (VisualTreeUtil.FindAncestor<ListBoxItem>(e.OriginalSource as DependencyObject)?.DataContext is FileItem { IsContainer: true } item)
        {
            NewTab(LocationOf(item));
            e.Handled = true;
        }
    }

    private void OnListMouseDown(object sender, MouseButtonEventArgs e)
    {
        var list = (ListBox)sender;
        var source = e.OriginalSource as DependencyObject;
        if (VisualTreeUtil.FindAncestor<ScrollBar>(source) is not null
            || VisualTreeUtil.FindAncestor<GridViewColumnHeader>(source) is not null
            || VisualTreeUtil.FindAncestor<TextBox>(source) is not null)
            return;

        var container = VisualTreeUtil.FindAncestor<ListBoxItem>(source);
        _pressPoint = e.GetPosition(list);
        _pressItem = container?.DataContext as FileItem;
        _pressDeferredSelect = false;

        if (container is not null && _pressItem is not null)
        {
            if (e.ClickCount == 2)
            {
                e.Handled = true;
                OpenItems(new[] { _pressItem }, newTab: Keyboard.Modifiers.HasFlag(ModifierKeys.Control));
                return;
            }

            // 이미 선택된 여러 항목을 끌 수 있도록, 단순 클릭의 ‘하나만 선택’은 마우스를 뗄 때로 미룹니다.
            if (container.IsSelected && Keyboard.Modifiers == ModifierKeys.None && list.SelectedItems.Count > 1)
            {
                _pressDeferredSelect = true;
                container.Focus();
                e.Handled = true;
            }
            return;
        }

        // 빈 곳: 사각형 선택 시작
        if (e.ClickCount == 2) return;
        _marqueeActive = true;
        _marqueeList = list;
        _marqueeBase = Keyboard.Modifiers.HasFlag(ModifierKeys.Control)
            ? list.SelectedItems.Cast<object>().ToHashSet()
            : new HashSet<object>();
        if (!Keyboard.Modifiers.HasFlag(ModifierKeys.Control)) list.UnselectAll();
        list.Focus();
        list.CaptureMouse();
        e.Handled = true;
    }

    private void OnListMouseMove(object sender, MouseEventArgs e)
    {
        var list = (ListBox)sender;
        if (_marqueeActive && ReferenceEquals(list, _marqueeList))
        {
            UpdateMarquee(list, e.GetPosition(list));
            return;
        }

        if (e.LeftButton != MouseButtonState.Pressed || _pressItem is null) return;
        var delta = e.GetPosition(list) - _pressPoint;
        if (Math.Abs(delta.X) < SystemParameters.MinimumHorizontalDragDistance
            && Math.Abs(delta.Y) < SystemParameters.MinimumVerticalDragDistance)
            return;

        var item = _pressItem;
        _pressItem = null;
        _pressDeferredSelect = false;
        StartDrag(list, item);
    }

    private void OnListMouseUp(object sender, MouseButtonEventArgs e)
    {
        var list = (ListBox)sender;
        if (_marqueeActive)
        {
            EndMarquee();
            e.Handled = true;
            return;
        }
        if (_pressDeferredSelect && _pressItem is not null)
        {
            list.SelectedItems.Clear();
            list.SelectedItem = _pressItem;
        }
        _pressDeferredSelect = false;
        _pressItem = null;
    }

    private void StartDrag(ListBox list, FileItem item)
    {
        if (!item.IsFileSystemItem) return;
        if (!list.SelectedItems.Contains(item))
        {
            list.SelectedItems.Clear();
            list.SelectedItem = item;
        }
        var items = list.SelectedItems.Cast<FileItem>().Where(i => i.IsFileSystemItem).ToList();
        if (items.Count == 0) return;

        var data = new DataObject();
        data.SetData(DragFormat, new DragPayload(item.DeviceId, items));
        try
        {
            DragDrop.DoDragDrop(list, data, DragDropEffects.Copy | DragDropEffects.Move);
        }
        finally
        {
            SetDropHighlight(null);
        }
    }

    private void UpdateMarquee(ListBox list, Point current)
    {
        var start = list.TranslatePoint(_pressPoint, MarqueeLayer);
        var end = list.TranslatePoint(current, MarqueeLayer);
        var rect = new Rect(start, end);
        Marquee.Visibility = Visibility.Visible;
        System.Windows.Controls.Canvas.SetLeft(Marquee, rect.X);
        System.Windows.Controls.Canvas.SetTop(Marquee, rect.Y);
        Marquee.Width = rect.Width;
        Marquee.Height = rect.Height;

        // 목록 좌표계로 겹치는 항목 선택
        var listRect = new Rect(_pressPoint, current);
        var selectedNow = new HashSet<object>(_marqueeBase ?? new HashSet<object>());
        foreach (var obj in list.Items)
        {
            if (list.ItemContainerGenerator.ContainerFromItem(obj) is not ListBoxItem c || !c.IsVisible) continue;
            Rect bounds;
            try { bounds = c.TransformToAncestor(list).TransformBounds(new Rect(c.RenderSize)); }
            catch (InvalidOperationException) { continue; }
            if (bounds.IntersectsWith(listRect)) selectedNow.Add(obj);
        }

        _syncingSelection = true;
        try
        {
            foreach (var obj in list.SelectedItems.Cast<object>().Where(o => !selectedNow.Contains(o)).ToList())
                list.SelectedItems.Remove(obj);
            foreach (var obj in selectedNow.Where(o => !list.SelectedItems.Contains(o)))
                list.SelectedItems.Add(obj);
        }
        finally
        {
            _syncingSelection = false;
        }
        _tab?.UpdateSelection(list.SelectedItems.Cast<FileItem>().ToList());

        // 가장자리 근처면 자동 스크롤
        var scroller = VisualTreeUtil.FindDescendant<ScrollViewer>(list);
        if (scroller is not null)
        {
            if (current.Y < 8) scroller.LineUp();
            else if (current.Y > list.ActualHeight - 8) scroller.LineDown();
        }
    }

    private void EndMarquee()
    {
        if (!_marqueeActive) return;
        _marqueeActive = false;
        Marquee.Visibility = Visibility.Collapsed;
        var list = _marqueeList;
        _marqueeList = null;
        _marqueeBase = null;
        if (list?.IsMouseCaptured == true) list.ReleaseMouseCapture();
        if (list is not null && _tab is not null)
            _tab.UpdateSelection(list.SelectedItems.Cast<FileItem>().ToList());
    }
}
