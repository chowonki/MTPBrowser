using Microsoft.UI;
using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Windows.Graphics;

namespace MTPBrowser;

/// <summary>
/// Windows 11 style copy dialog ("12% 완료"). Opens when a copy takes longer than a moment,
/// lists every running job, and closes itself when all of them are done.
/// </summary>
public sealed class ProgressWindow : Window
{
    private static ProgressWindow? current;
    private static readonly List<TransferJob> jobs = new();

    public static IReadOnlyList<TransferJob> Jobs => jobs;
    public static event Action? JobsChanged;

    public static void Add(TransferJob job)
    {
        jobs.Add(job);
        JobsChanged?.Invoke();
        var timer = App.Main!.DispatcherQueue.CreateTimer();
        timer.Interval = TimeSpan.FromMilliseconds(600);
        timer.IsRepeating = false;
        timer.Tick += (_, _) =>
        {
            if (!job.Finished && current is null) { current = new ProgressWindow(); current.Activate(); }
        };
        timer.Start();
    }

    public static void Remove(TransferJob job)
    {
        job.Finished = true;
        jobs.Remove(job);
        JobsChanged?.Invoke();
        if (jobs.Count == 0 && current is not null)
        {
            var w = current;
            current = null;
            w.Close();
        }
    }

    private readonly StackPanel list = new() { Spacing = 0 };
    private readonly DispatcherTimer timer = new() { Interval = TimeSpan.FromMilliseconds(250) };
    private readonly Dictionary<TransferJob, Row> rows = new();

    private ProgressWindow()
    {
        Title = "복사";
        SystemBackdrop = new Microsoft.UI.Xaml.Media.MicaBackdrop();
        ExtendsContentIntoTitleBar = true;

        var titleText = new TextBlock { Text = "복사", Margin = new Thickness(16, 10, 0, 0), FontSize = 12 };
        var root = new Grid { RowDefinitions = { new RowDefinition { Height = new GridLength(36) }, new RowDefinition() } };
        root.Children.Add(titleText);
        var scroller = new ScrollViewer { Content = list, Padding = new Thickness(20, 4, 20, 16) };
        Grid.SetRow(scroller, 1);
        root.Children.Add(scroller);
        Content = root;
        SetTitleBar(titleText);

        var presenter = OverlappedPresenter.Create();
        presenter.IsMaximizable = false;
        presenter.IsMinimizable = true;
        presenter.IsResizable = false;
        AppWindow.SetPresenter(presenter);
        try { AppWindow.SetIcon(Path.Combine(AppContext.BaseDirectory, "Assets", "AppIcon.ico")); } catch { }

        timer.Tick += (_, _) => Refresh();
        timer.Start();
        JobsChanged += Rebuild;
        Closed += (_, _) =>
        {
            timer.Stop();
            JobsChanged -= Rebuild;
            if (current == this) current = null;
        };
        Rebuild();
        PlaceNearMain();
    }

    private double Scale => (Content?.XamlRoot?.RasterizationScale) ?? GetDpiForWindow(WinRT.Interop.WindowNative.GetWindowHandle(this)) / 96.0;

    private void Rebuild()
    {
        list.Children.Clear();
        rows.Clear();
        foreach (var job in jobs)
        {
            var row = new Row(job);
            rows[job] = row;
            if (list.Children.Count > 0)
                list.Children.Add(new Border { Height = 1, Margin = new Thickness(0, 12, 0, 12), Background = (Brush)Application.Current.Resources["DividerStrokeColorDefaultBrush"] });
            list.Children.Add(row.View);
        }
        Refresh();
        int h = 36 + 16 + Math.Min(jobs.Count, 3) * 150;
        AppWindow.Resize(new SizeInt32((int)(500 * Scale), (int)(h * Scale)));
    }

    private void PlaceNearMain()
    {
        var main = App.Main!.AppWindow;
        var size = AppWindow.Size;
        AppWindow.Move(new PointInt32(main.Position.X + (main.Size.Width - size.Width) / 2,
                                      main.Position.Y + (main.Size.Height - size.Height) / 2));
    }

    private void Refresh()
    {
        foreach (var r in rows.Values) r.Update();
        if (jobs.Count == 1) Title = $"{(int)(jobs[0].Fraction * 100)}% 완료";
        else Title = $"작업 {jobs.Count}개 진행 중";
    }

    [System.Runtime.InteropServices.DllImport("user32.dll")]
    private static extern uint GetDpiForWindow(IntPtr hwnd);

    private sealed class Row
    {
        private readonly TransferJob job;
        private readonly TextBlock heading = new() { TextWrapping = TextWrapping.Wrap, FontSize = 13 };
        private readonly TextBlock percent = new() { FontSize = 20, FontWeight = Microsoft.UI.Text.FontWeights.SemiBold };
        private readonly ProgressBar bar = new() { Minimum = 0, Maximum = 1, Margin = new Thickness(0, 8, 0, 8) };
        private readonly TextBlock name = new() { TextTrimming = TextTrimming.CharacterEllipsis, FontSize = 12 };
        private readonly TextBlock detail = new() { FontSize = 12 };
        public readonly FrameworkElement View;

        public Row(TransferJob job)
        {
            this.job = job;
            name.Foreground = detail.Foreground = (Brush)Application.Current.Resources["TextFillColorSecondaryBrush"];
            var cancel = new Button
            {
                Content = new FontIcon { Glyph = "", FontSize = 12 },
                Width = 32, Height = 32, Padding = new Thickness(0),
                Background = new SolidColorBrush(Colors.Transparent), BorderThickness = new Thickness(0),
                VerticalAlignment = VerticalAlignment.Center,
            };
            ToolTipService.SetToolTip(cancel, "이 작업 취소");
            cancel.Click += (_, _) => job.Cancel.Cancel();

            var top = new Grid { ColumnDefinitions = { new ColumnDefinition(), new ColumnDefinition { Width = GridLength.Auto } } };
            top.Children.Add(percent);
            Grid.SetColumn(cancel, 1);
            top.Children.Add(cancel);

            var panel = new StackPanel { Spacing = 2 };
            panel.Children.Add(heading);
            panel.Children.Add(new Border { Height = 6 });
            panel.Children.Add(top);
            panel.Children.Add(bar);
            panel.Children.Add(name);
            panel.Children.Add(detail);
            View = panel;
            Update();
        }

        public void Update()
        {
            string count = job.FilesTotal > 0 ? $"{job.FilesTotal}개 항목을 " : "";
            heading.Text = $"{count}{job.Source}에서 {job.Destination}(으)로 {job.Verb}하는 중";
            if (job.Measuring || job.Total == 0)
            {
                percent.Text = "준비 중...";
                bar.IsIndeterminate = true;
                name.Text = "";
                detail.Text = "";
                return;
            }
            bar.IsIndeterminate = false;
            bar.Value = job.Fraction;
            percent.Text = $"{(int)(job.Fraction * 100)}% 완료";
            name.Text = string.IsNullOrEmpty(job.Current) ? "" : $"이름: {job.Current}";
            double secs = (DateTime.Now - job.Started).TotalSeconds;
            double rate = secs > 1 ? job.Done / secs : 0;
            string remain = rate > 0 ? Format.Remaining((job.Total - job.Done) / rate) : "계산 중...";
            string speed = rate > 0 ? $"속도: {Format.Size(rate)}/초 · " : "";
            int left = Math.Max(0, job.FilesTotal - job.FilesDone);
            detail.Text = $"{speed}남은 시간: {remain} · 남은 항목: {left}개 ({Format.Size(Math.Max(0, job.Total - job.Done))})";
        }
    }
}
