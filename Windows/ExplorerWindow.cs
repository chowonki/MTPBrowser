using Microsoft.Win32;
using System.IO;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Data;
using System.Windows.Input;
using System.Windows.Media;

namespace MTPBrowser;

sealed class ExplorerWindow : Window
{
    private readonly PortableDevices devices = new();
    private readonly List<DeviceEntry[]> history = new() { Array.Empty<DeviceEntry>() };
    private readonly ListBox sidebar = new();
    private readonly ListView files = new();
    private readonly TextBox search = new();
    private readonly StackPanel crumbs = new() { Orientation = Orientation.Horizontal };
    private readonly TextBlock status = new();
    private readonly List<Button> contentActions = new();
    private Button back = null!, forward = null!, up = null!;
    private DeviceEntry[] contents = Array.Empty<DeviceEntry>();
    private int position;
    private bool busy;
    private DeviceEntry[] PathParts => history[position];
    private string? Current => PathParts.LastOrDefault()?.Key;
    private DeviceEntry[] Selection => files.SelectedItems.Cast<DeviceEntry>().ToArray();

    private static Brush Color(string value) => (Brush)new BrushConverter().ConvertFromString(value)!;

    [STAThread]
    public static void Main() => new Application().Run(new ExplorerWindow());

    public ExplorerWindow()
    {
        Title = "MTP Browser";
        Width = 1050;
        Height = 680;
        MinWidth = 710;
        MinHeight = 440;
        FontFamily = new FontFamily("Segoe UI");
        FontSize = 14;
        Background = Color("#F3F6FA");

        var root = new DockPanel();
        Content = root;
        var top = new StackPanel { Margin = new Thickness(18, 14, 18, 8) };
        DockPanel.SetDock(top, Dock.Top);
        root.Children.Add(top);
        top.Children.Add(new TextBlock { Text = "MTP Browser", FontSize = 23, FontWeight = FontWeights.SemiBold });

        var address = new DockPanel { Margin = new Thickness(0, 13, 0, 8) };
        top.Children.Add(address);
        var arrows = new StackPanel { Orientation = Orientation.Horizontal };
        address.Children.Add(arrows);
        back = Action(arrows, "←", () => Move(-1), "Back");
        forward = Action(arrows, "→", () => Move(1), "Forward");
        up = Action(arrows, "↑", Up, "Up");
        Action(arrows, "↻", Refresh, "Refresh");
        search.Width = 220;
        search.Margin = new Thickness(8, 0, 0, 0);
        search.Padding = new Thickness(9, 6, 9, 5);
        search.ToolTip = "Search this folder by name";
        search.TextChanged += (_, _) => Filter();
        DockPanel.SetDock(search, Dock.Right);
        address.Children.Add(search);
        address.Children.Add(new Border {
            CornerRadius = new CornerRadius(7), Background = Brushes.White,
            BorderBrush = Color("#D6E1ED"), BorderThickness = new Thickness(1),
            Padding = new Thickness(7, 1, 7, 1),
            Child = new ScrollViewer { HorizontalScrollBarVisibility = ScrollBarVisibility.Hidden, VerticalScrollBarVisibility = ScrollBarVisibility.Disabled, Content = crumbs }
        });

        var commands = new WrapPanel { Margin = new Thickness(0, 3, 0, 3) };
        top.Children.Add(commands);
        contentActions.Add(Action(commands, "New folder", CreateFolder));
        contentActions.Add(Action(commands, "Upload files", UploadFiles));
        contentActions.Add(Action(commands, "Upload folder", UploadFolder));
        contentActions.Add(Action(commands, "Download", Download));
        contentActions.Add(Action(commands, "Rename", Rename));
        contentActions.Add(Action(commands, "Delete", Delete));

        status.Padding = new Thickness(17, 9, 17, 9);
        status.Foreground = Color("#42566D");
        status.Text = "Looking for devices…";
        DockPanel.SetDock(status, Dock.Bottom);
        root.Children.Add(status);

        var body = new Grid { Margin = new Thickness(18, 0, 18, 0) };
        root.Children.Add(body);
        body.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(224) });
        body.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        var nav = new DockPanel { Margin = new Thickness(0, 0, 12, 0) };
        body.Children.Add(nav);
        var navTitle = new TextBlock { Text = "USB DEVICES", FontWeight = FontWeights.SemiBold,
            FontSize = 12, Foreground = Color("#3D607E"), Margin = new Thickness(6, 12, 0, 9) };
        DockPanel.SetDock(navTitle, Dock.Top);
        nav.Children.Add(navTitle);
        sidebar.DisplayMemberPath = nameof(DeviceEntry.Name);
        sidebar.BorderThickness = new Thickness(0);
        sidebar.Background = Brushes.Transparent;
        sidebar.SelectionChanged += async (_, _) =>
        {
            if (!busy && sidebar.SelectedItem is DeviceEntry device && PathParts.FirstOrDefault()?.Key != device.Key)
                await Navigate(new[] { device });
        };
        nav.Children.Add(sidebar);

        files.View = Details();
        files.SelectionMode = SelectionMode.Extended;
        files.BorderThickness = new Thickness(0);
        files.MouseDoubleClick += async (_, _) => await EnterSelection();
        files.SelectionChanged += (_, _) => UpdateControls();
        files.AllowDrop = true;
        files.DragOver += (_, e) => { e.Effects = !busy && PathParts.Length >= 2 && e.Data.GetDataPresent(DataFormats.FileDrop)
            ? DragDropEffects.Copy : DragDropEffects.None; e.Handled = true; };
        files.Drop += async (_, e) =>
        {
            if (PathParts.Length >= 2 && Current is string folder && e.Data.GetData(DataFormats.FileDrop) is string[] paths)
                await Operate(() => devices.UploadAsync(folder, paths), "Upload requested. Check the Windows copy dialog.");
        };
        var listing = new Border { Background = Brushes.White, CornerRadius = new CornerRadius(8),
            BorderBrush = Color("#D6E1ED"), BorderThickness = new Thickness(1), Padding = new Thickness(2), Child = files };
        Grid.SetColumn(listing, 1);
        body.Children.Add(listing);
        PreviewKeyDown += HandleKey;
        Loaded += async (_, _) => await Refresh();
        Closed += (_, _) => devices.Dispose();
    }

    private static GridView Details()
    {
        var grid = new GridView();
        var cell = new FrameworkElementFactory(typeof(StackPanel));
        cell.SetValue(StackPanel.OrientationProperty, Orientation.Horizontal);
        var icon = new FrameworkElementFactory(typeof(TextBlock));
        icon.SetValue(TextBlock.FontFamilyProperty, new FontFamily("Segoe Fluent Icons"));
        icon.SetValue(TextBlock.ForegroundProperty, Color("#307995"));
        icon.SetValue(TextBlock.MarginProperty, new Thickness(0, 3, 9, 3));
        icon.SetBinding(TextBlock.TextProperty, new Binding(nameof(DeviceEntry.Icon)));
        cell.AppendChild(icon);
        var name = new FrameworkElementFactory(typeof(TextBlock));
        name.SetBinding(TextBlock.TextProperty, new Binding(nameof(DeviceEntry.Name)));
        cell.AppendChild(name);
        grid.Columns.Add(new GridViewColumn { Header = "Name", Width = 268, CellTemplate = new DataTemplate { VisualTree = cell } });
        grid.Columns.Add(new GridViewColumn { Header = "Date modified", Width = 145,
            DisplayMemberBinding = new Binding(nameof(DeviceEntry.Modified)) { StringFormat = "g" } });
        grid.Columns.Add(new GridViewColumn { Header = "Type", Width = 127, DisplayMemberBinding = new Binding(nameof(DeviceEntry.Type)) });
        grid.Columns.Add(new GridViewColumn { Header = "Size", Width = 120, DisplayMemberBinding = new Binding(nameof(DeviceEntry.Size)) });
        return grid;
    }

    private Button Action(Panel parent, string label, Func<Task> run, string? hint = null)
    {
        var button = new Button { Content = label, Padding = new Thickness(10, 4, 10, 4), MinHeight = 29,
            BorderThickness = new Thickness(0), Background = Color("#E5EEF6"), Margin = new Thickness(0, 0, 5, 0),
            ToolTip = hint ?? label };
        button.Click += async (_, _) => await run();
        parent.Children.Add(button);
        return button;
    }

    private void Filter() => files.ItemsSource = contents.Where(item =>
        item.Name.Contains(search.Text.Trim(), StringComparison.CurrentCultureIgnoreCase)).ToArray();

    private void UpdateControls()
    {
        back.IsEnabled = !busy && position > 0;
        forward.IsEnabled = !busy && position + 1 < history.Count;
        up.IsEnabled = !busy && Current is not null;
        sidebar.IsEnabled = !busy;
        for (int index = 0; index < contentActions.Count; index++)
            contentActions[index].IsEnabled = !busy && Current is not null && PathParts.Length >= 2 && (index switch
            {
                4 => Selection.Length == 1,
                3 or 5 => Selection.Length > 0,
                _ => true
            });
    }

    private async Task Load(DeviceEntry[] path, System.Action commit)
    {
        if (busy) return;
        busy = true;
        UpdateControls();
        status.Text = "Reading devices and folders…";
        try
        {
            var entries = await devices.ListAsync(path.LastOrDefault()?.Key);
            commit();
            contents = entries;
            search.Clear();
            Filter();
            if (path.Length == 0) sidebar.ItemsSource = entries;
            sidebar.SelectedItem = sidebar.Items.Cast<DeviceEntry>().FirstOrDefault(item => item.Key == path.FirstOrDefault()?.Key);
            crumbs.Children.Clear();
            Action(crumbs, "Devices", ResetDevices);
            for (int index = 0; index < path.Length; index++)
            {
                var prefix = path.Take(index + 1).ToArray();
                Action(crumbs, prefix[^1].Name, () => Navigate(prefix));
            }
            status.Text = path.Length == 0 && entries.Length == 0
                ? "No portable devices. Unlock your device and select USB File Transfer."
                : $"{entries.Length:N0} items";
        }
        catch (Exception error)
        {
            status.Text = $"Could not read the folder. {error.Message}";
            if (path.Length == 0) { contents = Array.Empty<DeviceEntry>(); sidebar.ItemsSource = contents; Filter(); }
        }
        finally { busy = false; UpdateControls(); }
    }

    private Task Refresh() => Load(PathParts, () => { });
    private Task ResetDevices() => Load(Array.Empty<DeviceEntry>(), () =>
    {
        history.Clear();
        history.Add(Array.Empty<DeviceEntry>());
        position = 0;
    });
    private Task Navigate(DeviceEntry[] path) => path.Length == 0 ? ResetDevices() : Load(path, () =>
    {
        history.RemoveRange(position + 1, history.Count - position - 1);
        history.Add(path);
        position++;
    });
    private Task Move(int offset)
    {
        int next = position + offset;
        return next >= 0 && next < history.Count ? Load(history[next], () => position = next) : Task.CompletedTask;
    }
    private Task Up() => PathParts.Length > 0 ? Navigate(PathParts[..^1]) : Task.CompletedTask;
    private Task EnterSelection() => Selection.FirstOrDefault() is { IsFolder: true } entry
        ? Navigate(PathParts.Append(entry).ToArray()) : Task.CompletedTask;

    private async Task Operate(Func<Task> operation, string message)
    {
        if (busy) return;
        busy = true;
        UpdateControls();
        status.Text = "Sending request to Windows…";
        try { await operation(); status.Text = message; }
        catch (Exception error) { status.Text = error.Message; }
        finally { busy = false; UpdateControls(); }
    }

    private Task UploadFiles()
    {
        if (Current is not string folder) return Task.CompletedTask;
        var dialog = new OpenFileDialog { Multiselect = true, Title = "Select files to upload" };
        return dialog.ShowDialog(this) == true
            ? Operate(() => devices.UploadAsync(folder, dialog.FileNames), "Upload requested. Check the Windows copy dialog.") : Task.CompletedTask;
    }

    private Task UploadFolder()
    {
        if (Current is not string folder) return Task.CompletedTask;
        var dialog = new OpenFolderDialog { Title = "Select a folder to upload" };
        return dialog.ShowDialog(this) == true
            ? Operate(() => devices.UploadAsync(folder, new[] { dialog.FolderName }), "Upload requested. Check the Windows copy dialog.") : Task.CompletedTask;
    }

    private Task Download()
    {
        string[] keys = Selection.Select(item => item.Key).ToArray();
        if (keys.Length == 0) return Task.CompletedTask;
        var dialog = new OpenFolderDialog { Title = "Download to" };
        return dialog.ShowDialog(this) == true
            ? Operate(() => devices.DownloadAsync(keys, dialog.FolderName), "Download requested. Check the Windows copy dialog.") : Task.CompletedTask;
    }

    private Task CreateFolder() => Current is string folder && AskName("New folder", "") is string name
        ? Operate(() => devices.CreateFolderAsync(folder, name), "Folder request sent. Press F5 to refresh.") : Task.CompletedTask;
    private Task Rename() => Selection.Length == 1 && Selection[0] is var entry && AskName("Rename", entry.Name) is string name
        ? Operate(() => devices.RenameAsync(entry.Key, name), "Rename requested. Press F5 to refresh.") : Task.CompletedTask;

    private Task Delete()
    {
        var keys = Selection.Select(item => item.Key).ToArray();
        return keys.Length > 0 && MessageBox.Show(this, $"Delete {keys.Length} selected item(s) from the device?",
            "Delete from device", MessageBoxButton.YesNo, MessageBoxImage.Warning, MessageBoxResult.No) == MessageBoxResult.Yes
            ? Operate(() => devices.DeleteAsync(keys), "Delete requested. Press F5 to refresh.") : Task.CompletedTask;
    }

    private string? AskName(string title, string value)
    {
        var dialog = new Window { Owner = this, Title = title, Width = 375, SizeToContent = SizeToContent.Height,
            WindowStartupLocation = WindowStartupLocation.CenterOwner, ResizeMode = ResizeMode.NoResize, ShowInTaskbar = false };
        var panel = new StackPanel { Margin = new Thickness(16) };
        var field = new TextBox { Text = value, Margin = new Thickness(0, 0, 0, 12) };
        var done = new Button { Content = title, IsDefault = true, Padding = new Thickness(10, 5, 10, 5) };
        done.Click += (_, _) =>
        {
            string name = field.Text.Trim();
            if (name.Length > 0 && name is not "." and not ".." && name.IndexOfAny(System.IO.Path.GetInvalidFileNameChars()) < 0)
                dialog.DialogResult = true;
            else MessageBox.Show(dialog, "Enter a valid file or folder name.");
        };
        panel.Children.Add(field);
        panel.Children.Add(done);
        dialog.Content = panel;
        dialog.Loaded += (_, _) => { field.Focus(); field.SelectAll(); };
        return dialog.ShowDialog() == true ? field.Text.Trim() : null;
    }

    private async void HandleKey(object sender, KeyEventArgs args)
    {
        if (busy) return;
        if (args.Key == Key.System && Keyboard.Modifiers.HasFlag(ModifierKeys.Alt))
        {
            Func<Task>? action = args.SystemKey switch { Key.Left => () => Move(-1), Key.Right => () => Move(1), Key.Up => Up, _ => null };
            if (action is not null) { args.Handled = true; await action(); }
        }
        else if (args.Key == Key.F5) { args.Handled = true; await Refresh(); }
        else if (args.Key == Key.Enter && files.IsKeyboardFocusWithin) { args.Handled = true; await EnterSelection(); }
        else if (contentActions[4].IsEnabled && args.Key == Key.F2 && files.IsKeyboardFocusWithin) { args.Handled = true; await Rename(); }
    }
}
