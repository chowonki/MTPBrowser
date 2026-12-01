using System.Collections.Specialized;
using System.ComponentModel;
using System.Windows;
using System.Windows.Threading;
using MtpExplorer.Services;

namespace MtpExplorer.Views;

/// <summary>
/// 탐색기의 복사 진행 창. 작업이 잠깐 이상 걸릴 때만 뜨고, 여러 작업은 한 창에 쌓이며,
/// 모두 끝나면 저절로 닫힙니다.
/// </summary>
public partial class CopyProgressWindow : Window
{
    private static CopyProgressWindow? _instance;
    private static readonly DispatcherTimer Timer = new() { Interval = TimeSpan.FromMilliseconds(250) };
    private bool _closing;

    private CopyProgressWindow()
    {
        InitializeComponent();
        Operations.ItemsSource = TransferEngine.Instance.Active;
    }

    /// <summary>앱 시작 시 한 번 호출: 전송 목록을 지켜보다가 필요하면 창을 띄웁니다.</summary>
    public static void Attach(Window owner)
    {
        Timer.Tick += (_, _) =>
        {
            var active = TransferEngine.Instance.Active;
            foreach (var op in active) op.Tick();

            var longRunning = active.Any(op => op.Elapsed > TimeSpan.FromMilliseconds(700));
            if (longRunning && _instance is null)
            {
                _instance = new CopyProgressWindow();
                if (owner.IsVisible) _instance.Owner = owner;
                _instance.Show();
            }
            else if (active.Count == 0)
            {
                Timer.Stop();
                _instance?.CloseQuietly();
                _instance = null;
            }
        };

        TransferEngine.Instance.Active.CollectionChanged += (_, e) =>
        {
            if (e.Action == NotifyCollectionChangedAction.Add && !Timer.IsEnabled) Timer.Start();
        };
    }

    private void CloseQuietly()
    {
        _closing = true;
        Close();
    }

    protected override void OnClosing(CancelEventArgs e)
    {
        // 사용자가 창을 닫으면 진행 중인 작업을 모두 취소 (탐색기와 같음)
        if (!_closing)
        {
            foreach (var op in TransferEngine.Instance.Active) op.Cancel();
            _instance = null;
        }
        base.OnClosing(e);
    }

    private void OnCancel(object sender, RoutedEventArgs e)
    {
        if (sender is FrameworkElement { Tag: TransferOperation op }) op.Cancel();
    }
}
