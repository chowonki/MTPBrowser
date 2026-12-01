using System.Collections.Specialized;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Threading;
using Microsoft.Win32;
using MtpExplorer.Models;
using MtpExplorer.Services;
using MtpExplorer.ViewModels;

namespace MtpExplorer.Views;

public partial class MainWindow
{
    private const string ClipboardMarker = "MtpExplorer.Clipboard";
    private const string DragFormat = "MtpExplorer.Items";
    private const long ClipboardPrepareLimit = 4L * 1024 * 1024 * 1024;

    private string? _clipboardToken;
    private Task<TransferResult>? _clipboardPreparation;
    private string? _lastDownloadFolder;

    // ═════════════ 열기 ═════════════

    private void OpenItems(IReadOnlyList<FileItem> items, bool newTab = false)
    {
        if (items.Count == 0) return;
        var containers = items.Where(i => i.IsContainer).ToList();
        if (containers.Count > 0 && items.Count == 1)
        {
            var target = LocationOf(containers[0]);
            if (newTab) NewTab(target);
            else _ = Navigate(target);
            return;
        }
        if (newTab)
        {
            foreach (var c in containers) NewTab(LocationOf(c));
        }
        var files = items.Where(i => i.IsFile).ToList();
        if (files.Count > 0) _ = OpenFilesAsync(files);
    }

    private static Location LocationOf(FileItem item) => item.Kind switch
    {
        ItemKind.Device => Location.Device(item.DeviceId),
        _ => Location.Folder(item.DeviceId, item.Path!),
    };

    /// <summary>파일을 임시 폴더로 받아서 Windows에 연결된 앱으로 엽니다.</summary>
    private async Task OpenFilesAsync(IReadOnlyList<FileItem> files)
    {
        if (files.Count > 15 && !Dialogs.Confirm(this, $"{files.Count}개 파일을 여시겠습니까?",
                "파일마다 앱이 하나씩 열릴 수 있습니다.", "열기"))
            return;

        var device = DeviceManager.Instance.Find(files[0].DeviceId);
        if (device is null) return;

        var temp = Path.Combine(Path.GetTempPath(), "MTPExplorer", "open", Guid.NewGuid().ToString("N")[..8]);
        Directory.CreateDirectory(temp);
        var result = await TransferEngine.Instance.DownloadAsync(device, files, temp, "임시 폴더", askConflicts: false, verb: "열기 준비");
        if (result.Cancelled) return;
        ReportErrors(result, "파일을 열 수 없습니다");

        foreach (var path in result.LocalPaths)
        {
            try
            {
                Process.Start(new ProcessStartInfo(path) { UseShellExecute = true });
            }
            catch (Exception)
            {
                // 연결된 앱이 없으면 ‘연결 프로그램’ 창
                try { Process.Start(new ProcessStartInfo("rundll32.exe", $"shell32.dll,OpenAs_RunDLL {path}")); }
                catch { /* 무시 */ }
            }
        }
    }

    // ═════════════ 새 폴더 ═════════════

    private async Task NewFolderAsync()
    {
        if (_tab is not { IsFolder: true } tab) return;
        var device = DeviceManager.Instance.Find(tab.Location.DeviceId);
        if (device is null) return;

        var names = tab.AllItems.Select(i => i.Name).ToHashSet(StringComparer.OrdinalIgnoreCase);
        var name = PathUtil.UniqueName("새 폴더", names.Contains, isFile: false);
        var path = PathUtil.Combine(tab.Location.Path!, name);
        try
        {
            await device.RunAsync(md => md.CreateDirectory(path));
        }
        catch (Exception ex)
        {
            Dialogs.Error(this, "폴더를 만들 수 없습니다", BrowserTab.DescribeError(ex));
            return;
        }

        var item = new FileItem(ItemKind.Folder, name, device.Id, path) { Device = device, Modified = DateTime.Now, Created = DateTime.Now };
        tab.PendingSelectName = name;
        tab.PendingRename = true;
        tab.ReplaceItems(Array.Empty<FileItem>(), new[] { item });
    }

    // ═════════════ 이름 바꾸기 (그 자리에서) ═════════════

    private void BeginRename(FileItem item)
    {
        if (!item.IsFileSystemItem) return;
        foreach (var other in _tab?.Items.Where(i => i.IsEditing) ?? Enumerable.Empty<FileItem>())
            other.IsEditing = false;
        ActiveList.ScrollIntoView(item);
        item.EditName = item.Name;
        item.IsEditing = true;
    }

    private void OnRenameBoxVisible(object sender, DependencyPropertyChangedEventArgs e)
    {
        if (sender is not TextBox box || e.NewValue is not true) return;
        Dispatcher.BeginInvoke(DispatcherPriority.Input, () =>
        {
            box.Focus();
            Keyboard.Focus(box);
            // 탐색기처럼 확장명은 빼고 선택
            var text = box.Text;
            var dot = box.DataContext is FileItem { IsFile: true } ? text.LastIndexOf('.') : -1;
            if (dot > 0) box.Select(0, dot);
            else box.SelectAll();
        });
    }

    private void OnRenameKeyDown(object sender, KeyEventArgs e)
    {
        if (sender is not TextBox { DataContext: FileItem item }) return;
        if (e.Key == Key.Enter)
        {
            e.Handled = true;
            _ = CommitRenameAsync(item);
            FocusItemLater(item);
        }
        else if (e.Key == Key.Escape)
        {
            e.Handled = true;
            item.IsEditing = false;
            FocusItemLater(item);
        }
    }

    private void OnRenameLostFocus(object sender, KeyboardFocusChangedEventArgs e)
    {
        if (sender is TextBox { DataContext: FileItem { IsEditing: true } item })
            _ = CommitRenameAsync(item);
    }

    private void FocusItemLater(FileItem item)
        => Dispatcher.BeginInvoke(DispatcherPriority.Input, () => FocusItem(item));

    private async Task CommitRenameAsync(FileItem item)
    {
        if (!item.IsEditing) return;
        item.IsEditing = false;
        var newName = item.EditName.Trim();
        if (newName == item.Name || newName.Length == 0) return;

        if (PathUtil.ValidateName(newName) is { } problem)
        {
            Dialogs.Error(this, "이름을 바꿀 수 없습니다", problem);
            return;
        }
        if (_tab?.AllItems.Any(i => i != item && string.Equals(i.Name, newName, StringComparison.OrdinalIgnoreCase)) == true)
        {
            Dialogs.Error(this, "이름을 바꿀 수 없습니다", $"이 위치에 이름이 ‘{newName}’인 항목이 이미 있습니다.");
            return;
        }
        if (item.IsFile && !string.Equals(Path.GetExtension(newName), item.Extension, StringComparison.OrdinalIgnoreCase)
            && !Dialogs.Confirm(this, "이름 바꾸기", "확장명을 변경하면 파일을 사용하지 못하게 될 수도 있습니다.\n변경하시겠습니까?", "예", "아니요"))
            return;

        var device = DeviceManager.Instance.Find(item.DeviceId);
        if (device is null || item.Path is null) return;
        try
        {
            var path = item.Path;
            await device.RunAsync(md => md.Rename(path, newName));
            item.ApplyRename(newName);
            _tab?.ReplaceItems(Array.Empty<FileItem>(), Array.Empty<FileItem>());
            _ = Dispatcher.BeginInvoke(DispatcherPriority.Loaded, () => SelectOnly(item));
        }
        catch (Exception ex)
        {
            Dialogs.Error(this, "이름을 바꿀 수 없습니다", BrowserTab.DescribeError(ex));
        }
    }

    // ═════════════ 삭제 ═════════════

    private async Task DeleteSelectionAsync()
    {
        var items = SelectedFileSystemItems;
        if (items.Count == 0 || _tab is null) return;
        var device = DeviceManager.Instance.Find(items[0].DeviceId);
        if (device is null) return;

        string title, message;
        if (items.Count == 1)
        {
            var item = items[0];
            title = item.IsFolder ? "이 폴더를 영구적으로 삭제하시겠습니까?" : "이 파일을 영구적으로 삭제하시겠습니까?";
            message = item.IsFolder
                ? $"{item.Name}\n\n휴대폰에는 휴지통이 없어 폴더와 그 안의 모든 항목이 바로 삭제됩니다."
                : $"{item.Name}\n유형: {item.TypeName}\n크기: {Format.Size(item.Size)}\n수정한 날짜: {item.ModifiedText}\n\n휴대폰에는 휴지통이 없어 바로 삭제됩니다.";
        }
        else
        {
            title = $"이 {items.Count}개 항목을 영구적으로 삭제하시겠습니까?";
            message = "휴대폰에는 휴지통이 없어 바로 삭제됩니다.";
        }

        if (!Dialogs.Confirm(this, title, message, "삭제", "취소", items.Count == 1 ? items[0].Icon48 : null)) return;

        var result = await TransferEngine.Instance.DeleteAsync(device, items);
        ReportErrors(result, "일부 항목을 삭제할 수 없습니다");
        if (_vm.Clipboard is { } clip && clip.Items.Any(items.Contains)) _vm.Clipboard = null;
        await _tab.RefreshAsync();
        _ = DeviceManager.RefreshStorageSpaceAsync(device);
    }

    // ═════════════ 복사 / 잘라내기 / 붙여넣기 ═════════════

    private void CopySelection(bool cut)
    {
        var items = SelectedFileSystemItems;
        if (items.Count == 0) return;
        var device = DeviceManager.Instance.Find(items[0].DeviceId);
        if (device is null) return;

        _vm.Clipboard = new DeviceClipboard(device, items, cut);
        var token = _clipboardToken = Guid.NewGuid().ToString("N");
        _clipboardPreparation = null;

        // 다른 앱의 이전 클립보드 내용이 붙여넣어지지 않도록 먼저 표시만 해 둡니다.
        var marker = new DataObject();
        marker.SetData(ClipboardMarker, MarkerStream(token));
        SetClipboard(marker);

        if (cut)
        {
            ShowStatus($"{items.Count}개 항목을 잘라냈습니다. 붙여 넣을 폴더에서 Ctrl+V를 누르세요.");
            return;
        }

        // Windows 탐색기에도 붙여 넣을 수 있도록 임시 폴더로 미리 받아 둡니다.
        var total = items.Sum(i => (long)i.Size);
        if (items.Any(i => i.IsFolder) || total <= ClipboardPrepareLimit)
            _clipboardPreparation = PrepareClipboardAsync(device, items, token);
        else
            ShowStatus("항목이 커서 Windows로 붙여넣기는 ‘PC로 복사’를 사용하세요.");
    }

    private async Task<TransferResult> PrepareClipboardAsync(DeviceEntry device, IReadOnlyList<FileItem> items, string token)
    {
        var temp = Path.Combine(Path.GetTempPath(), "MTPExplorer", "clipboard", token[..8]);
        Directory.CreateDirectory(temp);
        ShowStatus("복사 준비 중...");
        var result = await TransferEngine.Instance.DownloadAsync(device, items, temp, "클립보드", askConflicts: false, verb: "복사 준비");
        if (_clipboardToken != token) return result;

        if (result.Cancelled || result.LocalPaths.Count == 0)
        {
            ShowStatus("");
            return result;
        }

        var data = new DataObject();
        var files = new StringCollection();
        files.AddRange(result.LocalPaths.ToArray());
        data.SetFileDropList(files);
        data.SetData("Preferred DropEffect", new MemoryStream(BitConverter.GetBytes(1))); // DROPEFFECT_COPY
        data.SetData(ClipboardMarker, MarkerStream(token));
        SetClipboard(data);
        ShowStatus($"{items.Count}개 항목을 복사했습니다. Windows 탐색기에도 붙여 넣을 수 있습니다.");
        return result;
    }

    // 사용자 지정 형식은 직렬화 없이 그대로 오가도록 바이트 스트림으로 둡니다.
    private static MemoryStream MarkerStream(string token) => new(System.Text.Encoding.UTF8.GetBytes(token));

    private static string? ReadMarker(IDataObject? data)
    {
        try
        {
            if (data?.GetDataPresent(ClipboardMarker) != true) return null;
            return data.GetData(ClipboardMarker) switch
            {
                MemoryStream ms => System.Text.Encoding.UTF8.GetString(ms.ToArray()).TrimEnd('\0'),
                string text => text,
                _ => null,
            };
        }
        catch
        {
            return null;
        }
    }

    private static void SetClipboard(DataObject data)
    {
        for (var attempt = 0; attempt < 5; attempt++)
        {
            try
            {
                Clipboard.SetDataObject(data, true);
                return;
            }
            catch (COMException)
            {
                Thread.Sleep(60);
            }
        }
    }

    private async Task PasteAsync(Location? into = null, string? intoName = null)
    {
        if (_tab is null) return;
        var target = into ?? _tab.Location;
        if (!target.IsFolder) return;
        var device = DeviceManager.Instance.Find(target.DeviceId);
        if (device is null) return;
        var destName = intoName ?? BrowserTab.TitleFor(target);

        IDataObject? data = null;
        try { data = Clipboard.GetDataObject(); } catch (COMException) { }

        var ours = _clipboardToken is not null && ReadMarker(data) == _clipboardToken;
        if (!ours && data?.GetDataPresent(DataFormats.FileDrop) == true && data.GetData(DataFormats.FileDrop) is string[] paths)
        {
            // Windows 탐색기에서 복사한 파일
            var move = PreferredEffect(data) == DragDropEffects.Move;
            await UploadAsync(paths, device, target, destName, move);
            return;
        }

        if (_vm.Clipboard is not { } clip) return;

        if (clip.Cut)
        {
            await MoveOrCopyWithinAsync(clip.Device, clip.Items, device, target, destName, move: true);
            _vm.Clipboard = null;
            return;
        }

        // 복사 준비가 끝났으면 받아 둔 파일을 그대로 올립니다.
        if (_clipboardPreparation is { } prep)
        {
            var prepared = await prep;
            if (prepared.Clean && prepared.LocalPaths.Count > 0)
            {
                await UploadAsync(prepared.LocalPaths, device, target, destName, move: false);
                return;
            }
        }
        await MoveOrCopyWithinAsync(clip.Device, clip.Items, device, target, destName, move: false);
    }

    private static DragDropEffects PreferredEffect(IDataObject data)
    {
        try
        {
            if (data.GetData("Preferred DropEffect") is MemoryStream ms && ms.Length >= 4)
            {
                var bytes = new byte[4];
                ms.Position = 0;
                ms.ReadExactly(bytes);
                return (DragDropEffects)BitConverter.ToInt32(bytes, 0);
            }
        }
        catch
        {
            // 무시
        }
        return DragDropEffects.Copy;
    }

    private async Task UploadAsync(IReadOnlyList<string> paths, DeviceEntry device, Location target, string destName, bool move)
    {
        var result = await TransferEngine.Instance.UploadAsync(paths, device, target.Path!, destName, move);
        ReportErrors(result, "일부 항목을 복사할 수 없습니다");
        await AfterChangeAsync(device, target, result.LocalPaths.Select(PathUtil.FileName));
    }

    private async Task MoveOrCopyWithinAsync(DeviceEntry source, IReadOnlyList<FileItem> items, DeviceEntry device,
        Location target, string destName, bool move)
    {
        // 폴더를 자기 자신 안으로 옮길 수 없음
        if (source == device && items.Any(i => i.IsFolder && PathUtil.IsSameOrInside(target.Path!, i.Path!)))
        {
            Dialogs.Error(this, "작업을 완료할 수 없습니다", "대상 폴더가 원본 폴더의 하위 폴더입니다.");
            return;
        }
        // 같은 폴더로 이동하면 할 일이 없음
        if (move && source == device && items.All(i => Location.SamePath(PathUtil.Parent(i.Path!), target.Path!)))
            return;

        var result = await TransferEngine.Instance.CopyBetweenAsync(source, items, device, target.Path!, destName, move);
        ReportErrors(result, move ? "일부 항목을 이동할 수 없습니다" : "일부 항목을 복사할 수 없습니다");
        await AfterChangeAsync(device, target, result.LocalPaths.Select(PathUtil.FileName));
        if (move)
        {
            foreach (var tab in _vm.Tabs.Where(t => t.IsFolder && t.Location.DeviceId == source.Id && t != _tab))
                _ = tab.RefreshAsync();
            if (_tab is { IsFolder: true } current && current.Location.DeviceId == source.Id && !current.Location.Equals(target))
                await current.RefreshAsync();
        }
    }

    /// <summary>복사·이동이 끝나면 대상 폴더를 보고 있는 탭을 새로 고치고, 새 항목을 선택합니다.</summary>
    private async Task AfterChangeAsync(DeviceEntry device, Location target, IEnumerable<string> newNames)
    {
        var names = newNames.ToList();
        foreach (var tab in _vm.Tabs.Where(t => t.Location.Equals(target)))
        {
            if (tab == _tab && names.Count > 0)
            {
                foreach (var item in tab.SelectedItems) item.IsSelectedHint = false;
                tab.PendingSelectName = names[0];
            }
            await tab.RefreshAsync();
        }
        _ = DeviceManager.RefreshStorageSpaceAsync(device);
    }

    // ═════════════ PC로 복사 / PC에서 올리기 ═════════════

    private async Task CopyToPcAsync(IReadOnlyList<FileItem>? items = null)
    {
        items ??= SelectedFileSystemItems;
        if (items.Count == 0) return;
        var device = DeviceManager.Instance.Find(items[0].DeviceId);
        if (device is null) return;

        var dialog = new OpenFolderDialog
        {
            Title = "복사할 위치 선택",
            InitialDirectory = _lastDownloadFolder ?? Environment.GetFolderPath(Environment.SpecialFolder.MyPictures),
        };
        if (dialog.ShowDialog(this) != true) return;
        _lastDownloadFolder = dialog.FolderName;

        var result = await TransferEngine.Instance.DownloadAsync(device, items, dialog.FolderName,
            Path.GetFileName(dialog.FolderName.TrimEnd('\\')) is { Length: > 0 } n ? n : dialog.FolderName);
        ReportErrors(result, "일부 항목을 복사할 수 없습니다");
        if (!result.Cancelled && result.LocalPaths.Count > 0)
            ShowStatus($"{result.LocalPaths.Count}개 항목을 ‘{dialog.FolderName}’에 복사했습니다.");
    }

    private async Task UploadFilesAsync(bool folders)
    {
        if (_tab is not { IsFolder: true } tab) return;
        var device = DeviceManager.Instance.Find(tab.Location.DeviceId);
        if (device is null) return;

        string[] paths;
        if (folders)
        {
            var dialog = new OpenFolderDialog { Title = "휴대폰으로 복사할 폴더 선택", Multiselect = true };
            if (dialog.ShowDialog(this) != true) return;
            paths = dialog.FolderNames;
        }
        else
        {
            var dialog = new OpenFileDialog { Title = "휴대폰으로 복사할 파일 선택", Multiselect = true };
            if (dialog.ShowDialog(this) != true) return;
            paths = dialog.FileNames;
        }
        if (paths.Length == 0) return;
        await UploadAsync(paths, device, tab.Location, tab.Title, move: false);
    }

    // ═════════════ 속성 / 고정 / 경로 복사 ═════════════

    private void ShowProperties()
    {
        if (_tab is null) return;
        var items = Selection;
        if (items.Count == 0)
        {
            // 현재 폴더/기기의 속성
            if (_tab.Location.IsHome) return;
            var device = DeviceManager.Instance.Find(_tab.Location.DeviceId);
            FileItem self;
            if (_tab.Location.IsDeviceRoot)
            {
                if (device is null) return;
                self = new FileItem(ItemKind.Device, device.Name, device.Id, null) { Device = device };
            }
            else
            {
                var storage = device?.Storages.FirstOrDefault(s => Location.SamePath(s.RootPath, _tab.Location.Path!));
                self = storage is not null
                    ? new FileItem(ItemKind.Storage, storage.Name, storage.Device.Id, storage.RootPath) { Device = device, Storage = storage }
                    : new FileItem(ItemKind.Folder, _tab.Title, _tab.Location.DeviceId!, _tab.Location.Path);
            }
            Dialogs.Properties(this, new[] { self }, LocationText(_tab.Location.Parent() ?? Location.Home));
            return;
        }
        Dialogs.Properties(this, items, LocationText(_tab.Location));
    }

    private void PinSelection()
    {
        if (_tab is null) return;
        var targets = Selection.Where(i => i.IsFolder || i.IsStorage).ToList();
        if (targets.Count == 0 && _tab.IsFolder)
        {
            _vm.Pin(_tab.Location, _tab.Title);
            return;
        }
        foreach (var item in targets) _vm.Pin(LocationOf(item), item.Name);
    }

    private void CopyPath()
    {
        if (_tab is null) return;
        var text = Selection.Count == 0
            ? LocationText(_tab.Location)
            : string.Join(Environment.NewLine, Selection.Select(i => LocationText(_tab.Location) + "\\" + i.Name));
        try { Clipboard.SetText(text); } catch (COMException) { }
        ShowStatus("경로를 복사했습니다.");
    }

    private void SelectAll()
    {
        ActiveList.SelectAll();
    }

    private void SelectNone() => ActiveList.UnselectAll();

    private void InvertSelection()
    {
        var list = ActiveList;
        var selected = list.SelectedItems.Cast<object>().ToHashSet();
        _syncingSelection = true;
        list.SelectedItems.Clear();
        foreach (var item in list.Items)
            if (!selected.Contains(item)) list.SelectedItems.Add(item);
        _syncingSelection = false;
        _tab?.UpdateSelection(list.SelectedItems.Cast<FileItem>().ToList());
    }

    private void ReportErrors(TransferResult result, string title)
    {
        if (result.Errors.Count == 0 || result.Cancelled) return;
        var shown = result.Errors.Take(5).ToList();
        var more = result.Errors.Count > shown.Count ? $"\n…외 {result.Errors.Count - shown.Count}개" : "";
        Dialogs.Error(this, title, string.Join("\n", shown) + more);
    }

    // ═════════════ 끌어 놓기 (드롭) ═════════════

    private sealed record DragPayload(string DeviceId, IReadOnlyList<FileItem> Items);

    private DragDropEffects DropEffectFor(DragEventArgs e, Location target)
    {
        if (!target.IsFolder) return DragDropEffects.None;
        var ctrl = (e.KeyStates & DragDropKeyStates.ControlKey) != 0;
        var shift = (e.KeyStates & DragDropKeyStates.ShiftKey) != 0;

        if (e.Data.GetDataPresent(DragFormat) && e.Data.GetData(DragFormat) is DragPayload payload)
        {
            // 자기 자신이나 하위 폴더에는 놓을 수 없음
            if (payload.DeviceId == target.DeviceId &&
                payload.Items.Any(i => i.IsFolder && PathUtil.IsSameOrInside(target.Path!, i.Path!)))
                return DragDropEffects.None;
            if (payload.DeviceId == target.DeviceId &&
                payload.Items.All(i => Location.SamePath(PathUtil.Parent(i.Path!), target.Path!)))
                return DragDropEffects.None;
            if (ctrl) return DragDropEffects.Copy;
            if (shift) return DragDropEffects.Move;
            return payload.DeviceId == target.DeviceId ? DragDropEffects.Move : DragDropEffects.Copy;
        }

        if (e.Data.GetDataPresent(DataFormats.FileDrop))
            return shift ? DragDropEffects.Move : DragDropEffects.Copy;

        return DragDropEffects.None;
    }

    private async Task DropOnLocationAsync(DragEventArgs e, Location target, string targetName)
    {
        var effect = DropEffectFor(e, target);
        if (effect == DragDropEffects.None) return;
        var device = DeviceManager.Instance.Find(target.DeviceId);
        if (device is null) return;

        if (e.Data.GetDataPresent(DragFormat) && e.Data.GetData(DragFormat) is DragPayload payload)
        {
            var source = DeviceManager.Instance.Find(payload.DeviceId);
            if (source is null) return;
            await MoveOrCopyWithinAsync(source, payload.Items, device, target, targetName, effect == DragDropEffects.Move);
        }
        else if (e.Data.GetData(DataFormats.FileDrop) is string[] paths)
        {
            await UploadAsync(paths, device, target, targetName, effect == DragDropEffects.Move);
        }
    }

    private FileItem? _dropHighlight;

    private void SetDropHighlight(FileItem? item)
    {
        if (_dropHighlight == item) return;
        if (_dropHighlight is not null) _dropHighlight.IsDropTarget = false;
        _dropHighlight = item;
        if (item is not null) item.IsDropTarget = true;
    }

    private (Location Target, string Name)? DropTargetAt(DragEventArgs e)
    {
        if (_tab is null) return null;
        var container = VisualTreeUtil.FindAncestor<ListBoxItem>(e.OriginalSource as DependencyObject);
        if (container?.DataContext is FileItem { IsContainer: true, IsDevice: false } folder && folder.Path is not null)
            return (Location.Folder(folder.DeviceId, folder.Path), folder.Name);
        return _tab.IsFolder ? (_tab.Location, _tab.Title) : null;
    }

    private void OnContentDragOver(object sender, DragEventArgs e)
    {
        var target = DropTargetAt(e);
        var container = VisualTreeUtil.FindAncestor<ListBoxItem>(e.OriginalSource as DependencyObject);
        SetDropHighlight(container?.DataContext is FileItem { IsContainer: true } f ? f : null);
        e.Effects = target is { } t ? DropEffectFor(e, t.Target) : DragDropEffects.None;
        e.Handled = true;
    }

    private void OnContentDrop(object sender, DragEventArgs e)
    {
        SetDropHighlight(null);
        var target = DropTargetAt(e);
        e.Handled = true;
        if (target is { } t) _ = DropOnLocationAsync(e, t.Target, t.Name);
    }
}
