using System.IO;
using System.Windows.Threading;
using System.Runtime.InteropServices;

namespace MTPBrowser;

record DeviceEntry(string Key, string Name, bool IsFolder, string Type, long? Bytes, DateTime? Modified)
{
    public string Icon => IsFolder ? "\uE8B7" : "\uE8A5";
    public string Size => Bytes is long value ? $"{value:N0} B" : "";
}

sealed class PortableDevices : IDisposable
{
    private readonly TaskCompletionSource<Dispatcher> ready = new(TaskCreationOptions.RunContinuationsAsynchronously);
    private readonly Dictionary<string, object> folders = new();
    private readonly Dictionary<string, object> items = new();
    private dynamic? shell;

    public PortableDevices()
    {
        var thread = new Thread(() =>
        {
            ready.SetResult(Dispatcher.CurrentDispatcher);
            Dispatcher.Run();
            folders.Clear();
            items.Clear();
            if (shell is not null) Marshal.FinalReleaseComObject((object)shell);
        }) { IsBackground = true, Name = "Windows Shell MTP" };
        thread.SetApartmentState(ApartmentState.STA);
        thread.Start();
    }

    private dynamic Shell => shell ??= Activator.CreateInstance(Type.GetTypeFromProgID("Shell.Application")!)
        ?? throw new InvalidOperationException("Windows Shell could not be started.");

    private async Task<T> Run<T>(Func<T> action)
    {
        var dispatcher = await ready.Task.ConfigureAwait(false);
        return await dispatcher.InvokeAsync(action).Task.ConfigureAwait(false);
    }

    public Task<DeviceEntry[]> ListAsync(string? folderKey) => Run(() =>
    {
        bool devices = folderKey is null;
        dynamic folder = devices ? Shell.NameSpace(17) : Folder(folderKey!);
        if (folder is null) throw new InvalidOperationException("The folder is no longer available.");
        var result = new List<DeviceEntry>();
        dynamic contents = folder.Items();
        int count = contents.Count;
        for (int index = 0; index < count; index++)
        {
            dynamic item = contents.Item(index);
            if (item is null) continue;
            bool isFolder = item.IsFolder;
            if (devices && (!isFolder || item.IsFileSystem || item.IsLink)) continue;
            string name = item.Name;
            string path = item.Path;
            string key = string.IsNullOrWhiteSpace(path)
                ? (folderKey ?? "") + "/" + name
                : path;
            items[key] = item;
            if (isFolder) folders.Remove(key);
            long? size = null;
            DateTime? modified = null;
            if (!isFolder)
            {
                object? value = ReadProperty(() => item.ExtendedProperty("System.Size"));
                if (value is not null && long.TryParse(value.ToString(), out long bytes)) size = bytes;
            }
            if (!devices)
            {
                object? value = ReadProperty(() => item.ExtendedProperty("System.DateModified"));
                if (value is DateTime date && date.Year > 1900) modified = date;
            }
            result.Add(new DeviceEntry(key, name, isFolder, devices ? "Portable device" : (string)item.Type, size, modified));
        }
        return result.OrderByDescending(item => item.IsFolder)
            .ThenBy(item => item.Name, StringComparer.CurrentCultureIgnoreCase).ToArray();
    });

    private static object? ReadProperty(Func<object?> property)
    {
        try { return property(); }
        catch (COMException) { return null; }
    }

    private dynamic Folder(string key)
    {
        if (folders.TryGetValue(key, out var cached)) return cached;
        dynamic folder = ((dynamic)items[key]).GetFolder;
        if (folder is null) throw new InvalidOperationException("Windows could not open that device folder.");
        folders[key] = folder;
        return folder;
    }

    public Task UploadAsync(string folder, string[] paths) => Run(() =>
    {
        dynamic target = Folder(folder);
        foreach (string path in paths) target.CopyHere(path);
        return true;
    });

    public Task DownloadAsync(string[] keys, string path) => Run(() =>
    {
        dynamic target = Shell.NameSpace(path);
        if (target is null) throw new DirectoryNotFoundException(path);
        foreach (string key in keys) target.CopyHere((dynamic)items[key]);
        return true;
    });

    public Task CreateFolderAsync(string folder, string name) => Run(() =>
    {
        Folder(folder).NewFolder(name);
        return true;
    });

    public Task RenameAsync(string key, string name) => Run(() =>
    {
        ((dynamic)items[key]).Name = name;
        return true;
    });

    public Task DeleteAsync(string[] keys) => Run(() =>
    {
        foreach (string key in keys) ((dynamic)items[key]).InvokeVerb("delete");
        return true;
    });

    public void Dispose() => ready.Task.GetAwaiter().GetResult().BeginInvokeShutdown(DispatcherPriority.Background);
}
