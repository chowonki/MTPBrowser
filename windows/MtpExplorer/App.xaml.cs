using System.IO;
using System.Windows;
using System.Windows.Threading;
using MtpExplorer.Models;
using MtpExplorer.Views;

namespace MtpExplorer;

public partial class App : Application
{
    protected override void OnStartup(StartupEventArgs e)
    {
        base.OnStartup(e);
        AppSettings.Load();
        CleanupTemp();

        DispatcherUnhandledException += OnUnhandledException;
        TaskScheduler.UnobservedTaskException += (_, args) => args.SetObserved();

        var window = new MainWindow();
        MainWindow = window;
        window.Show();
    }

    protected override void OnExit(ExitEventArgs e)
    {
        AppSettings.Save();
        CleanupTemp();
        base.OnExit(e);
    }

    private static void OnUnhandledException(object sender, DispatcherUnhandledExceptionEventArgs e)
    {
        e.Handled = true;
        Dialogs.Error(Current?.MainWindow, "문제가 발생했습니다", e.Exception.Message);
    }

    /// <summary>열기·복사하려고 내려받은 임시 파일 정리 (하루 지난 것만).</summary>
    private static void CleanupTemp()
    {
        try
        {
            var root = Path.Combine(Path.GetTempPath(), "MTPExplorer");
            if (!Directory.Exists(root)) return;
            foreach (var dir in Directory.EnumerateDirectories(root, "*", SearchOption.TopDirectoryOnly)
                         .SelectMany(d => Directory.EnumerateDirectories(d)))
            {
                try
                {
                    if (Directory.GetLastWriteTime(dir) < DateTime.Now.AddDays(-1))
                        Directory.Delete(dir, true);
                }
                catch
                {
                    // 사용 중인 파일은 다음에 정리
                }
            }
        }
        catch
        {
            // 무시
        }
    }
}
