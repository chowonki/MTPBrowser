using Microsoft.UI.Xaml;

namespace MTPBrowser;

public partial class App : Application
{
    public static MainWindow? Main { get; private set; }

    public App()
    {
        InitializeComponent();
        DebugSettings.XamlResourceReferenceFailed += (_, e) => Log.Write("xaml resource: " + e.Message);
        DebugSettings.BindingFailed += (_, e) => Log.Write("binding: " + e.Message);
        UnhandledException += (_, e) =>
        {
            Log.Write("unhandled: " + e.Exception);
            e.Handled = true;
        };
    }

    protected override void OnLaunched(LaunchActivatedEventArgs args)
    {
        try
        {
            Main = new MainWindow();
            Main.Activate();
        }
        catch (Exception e)
        {
            Log.Write("startup failed: " + e.Message + " | " + e.InnerException?.Message);
            XamlDiagnose();
            throw;
        }
    }
}

public partial class App
{
    /// <summary>Re-parses MainWindow.xaml with XamlReader (which reports line numbers) to find a parse error.</summary>
    private static void XamlDiagnose()
    {
        try
        {
            string text = File.ReadAllText(Path.Combine(AppContext.BaseDirectory, "MainWindow.xaml"));
            string[] events = { "Loaded", "Click", "ItemClick", "RightTapped", "ItemClicked", "TextChanged", "DragOver", "Drop",
                "DragItemsStarting", "DoubleTapped", "SelectionChanged", "KeyDown", "ContainerContentChanging" };
            foreach (var ev in events)
                text = System.Text.RegularExpressions.Regex.Replace(text, "\\s" + ev + "=\"[A-Za-z_]+\"", "");
            text = System.Text.RegularExpressions.Regex.Replace(text, "\\s[\\w.:]+=\"\\{x:Bind[^\"]*\"", "");
            text = System.Text.RegularExpressions.Regex.Replace(text, "\\sx:DataType=\"[^\"]*\"", "");
            text = text.Replace("x:Class=\"MTPBrowser.MainWindow\"", "");
            int start = text.IndexOf("<Grid x:Name=\"Root\"");
            int end = text.LastIndexOf("</Grid>") + "</Grid>".Length;
            string grid = text[start..end].Replace("<Grid x:Name=\"Root\"",
                "<Grid xmlns=\"http://schemas.microsoft.com/winfx/2006/xaml/presentation\" xmlns:x=\"http://schemas.microsoft.com/winfx/2006/xaml\" xmlns:local=\"using:MTPBrowser\" x:Name=\"Root\"");
            try { Microsoft.UI.Xaml.Markup.XamlReader.Load(grid); Log.Write("diag: grid parsed OK"); }
            catch (Exception e) { Log.Write("diag grid: " + e.Message); }
            try
            {
                Microsoft.UI.Xaml.Markup.XamlReader.Load("<MicaBackdrop xmlns=\"http://schemas.microsoft.com/winfx/2006/xaml/presentation\" Kind=\"BaseAlt\" />");
                Log.Write("diag: mica OK");
            }
            catch (Exception e) { Log.Write("diag mica: " + e.Message); }
        }
        catch (Exception e) { Log.Write("diag failed: " + e); }
    }
}

static class Log
{
    static readonly string? path = Environment.GetEnvironmentVariable("MTP_LOG");
    static readonly object gate = new();

    public static void Write(string s)
    {
        System.Diagnostics.Debug.WriteLine(s);
        if (string.IsNullOrEmpty(path)) return;
        lock (gate)
        {
            try { File.AppendAllText(path, $"[{DateTime.Now:HH:mm:ss.fff}] {s}{Environment.NewLine}"); } catch { }
        }
    }
}
