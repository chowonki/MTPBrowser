using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using MtpExplorer.Models;
using MtpExplorer.Services;

namespace MtpExplorer.Views;

/// <summary>Windows 11 콘텐츠 대화 상자 모양의 간단한 창들.</summary>
public static class Dialogs
{
    private static Window CreateShell(Window? owner, string windowTitle, FrameworkElement body, out StackPanel footer)
    {
        var window = new Window
        {
            Title = windowTitle,
            SizeToContent = SizeToContent.WidthAndHeight,
            ResizeMode = ResizeMode.NoResize,
            WindowStartupLocation = owner is null ? WindowStartupLocation.CenterScreen : WindowStartupLocation.CenterOwner,
            ShowInTaskbar = owner is null,
            MinWidth = 420,
            MaxWidth = 560,
            FontFamily = (FontFamily)Application.Current.FindResource("UiFont"),
        };
        if (owner is { IsVisible: true }) window.Owner = owner;

        var root = new DockPanel();
        footer = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            HorizontalAlignment = HorizontalAlignment.Right,
        };
        var footerBorder = new Border
        {
            Padding = new Thickness(24),
            Child = footer,
            BorderThickness = new Thickness(0, 1, 0, 0),
        };
        footerBorder.SetResourceReference(Border.BackgroundProperty, "SolidBackgroundFillColorBaseBrush");
        footerBorder.SetResourceReference(Border.BorderBrushProperty, "CardStrokeColorDefaultBrush");
        DockPanel.SetDock(footerBorder, Dock.Bottom);
        root.Children.Add(footerBorder);

        body.Margin = new Thickness(24, 20, 24, 24);
        root.Children.Add(body);
        window.Content = root;
        return window;
    }

    private static Button AddButton(StackPanel footer, string text, bool primary, Action onClick)
    {
        var button = new Button
        {
            Content = text,
            MinWidth = 120,
            Height = 32,
            Margin = new Thickness(8, 0, 0, 0),
            IsDefault = primary,
        };
        if (primary && Application.Current.TryFindResource("AccentButtonStyle") is Style accent)
            button.Style = accent;
        button.Click += (_, _) => onClick();
        footer.Children.Add(button);
        return button;
    }

    private static TextBlock TitleText(string text)
    {
        var t = new TextBlock
        {
            Text = text,
            FontSize = 20,
            FontWeight = FontWeights.SemiBold,
            TextWrapping = TextWrapping.Wrap,
            Margin = new Thickness(0, 0, 0, 12),
        };
        t.SetResourceReference(TextBlock.ForegroundProperty, "TextFillColorPrimaryBrush");
        return t;
    }

    private static TextBlock BodyText(string text)
    {
        var t = new TextBlock { Text = text, TextWrapping = TextWrapping.Wrap, FontSize = 14, LineHeight = 20 };
        t.SetResourceReference(TextBlock.ForegroundProperty, "TextFillColorPrimaryBrush");
        return t;
    }

    public static bool Confirm(Window? owner, string title, string message, string primary, string secondary = "취소",
        ImageSource? image = null)
    {
        var body = new DockPanel();
        if (image is not null)
        {
            var img = new Image { Source = image, Width = 48, Height = 48, Margin = new Thickness(0, 0, 16, 0), VerticalAlignment = VerticalAlignment.Top };
            DockPanel.SetDock(img, Dock.Left);
            body.Children.Add(img);
        }
        var text = new StackPanel();
        text.Children.Add(TitleText(title));
        text.Children.Add(BodyText(message));
        body.Children.Add(text);

        var result = false;
        var window = CreateShell(owner, "MTP 탐색기", body, out var footer);
        AddButton(footer, primary, true, () => { result = true; window.Close(); });
        AddButton(footer, secondary, false, () => window.Close()).IsCancel = true;
        window.ShowDialog();
        return result;
    }

    public static void Error(Window? owner, string title, string message)
    {
        var body = new StackPanel();
        var header = new StackPanel { Orientation = Orientation.Horizontal };
        var glyph = new TextBlock
        {
            Text = "", // ErrorBadge
            FontFamily = (FontFamily)Application.Current.FindResource("IconFont"),
            FontSize = 20,
            Margin = new Thickness(0, 2, 10, 12),
            VerticalAlignment = VerticalAlignment.Top,
        };
        glyph.SetResourceReference(TextBlock.ForegroundProperty, "SystemFillColorCriticalBrush");
        header.Children.Add(glyph);
        header.Children.Add(TitleText(title));
        body.Children.Add(header);
        body.Children.Add(BodyText(message));

        var window = CreateShell(owner, "MTP 탐색기", body, out var footer);
        AddButton(footer, "확인", true, () => window.Close()).IsCancel = true;
        window.ShowDialog();
    }

    public static void Info(Window? owner, string title, string message)
    {
        var body = new StackPanel();
        body.Children.Add(TitleText(title));
        body.Children.Add(BodyText(message));
        var window = CreateShell(owner, "MTP 탐색기", body, out var footer);
        AddButton(footer, "확인", true, () => window.Close()).IsCancel = true;
        window.ShowDialog();
    }

    /// <summary>탐색기의 ‘파일 바꾸기 또는 건너뛰기’ 대화 상자.</summary>
    public static ConflictAnswer AskConflict(Window? owner, ConflictRequest request)
    {
        var answer = new ConflictAnswer(ConflictChoice.Skip, false);
        var body = new StackPanel();
        body.Children.Add(TitleText("파일 바꾸기 또는 건너뛰기"));
        body.Children.Add(BodyText($"대상 ‘{request.DestinationName}’에 이름이 ‘{request.Name}’인 파일이 이미 있습니다."));

        var applyAll = new CheckBox { Content = "나머지 충돌에도 모두 같은 작업 적용", Margin = new Thickness(0, 16, 0, 0) };

        Window? window = null;
        StackPanel Choice(string glyph, string text, ConflictChoice choice)
        {
            var row = new StackPanel { Orientation = Orientation.Horizontal };
            var g = new TextBlock
            {
                Text = glyph,
                FontFamily = (FontFamily)Application.Current.FindResource("IconFont"),
                FontSize = 18,
                Margin = new Thickness(0, 0, 14, 0),
                VerticalAlignment = VerticalAlignment.Center,
            };
            g.SetResourceReference(TextBlock.ForegroundProperty, "AccentTextFillColorPrimaryBrush");
            row.Children.Add(g);
            row.Children.Add(new TextBlock { Text = text, FontSize = 14, VerticalAlignment = VerticalAlignment.Center });

            var button = new Button
            {
                Content = row,
                Style = (Style)Application.Current.FindResource("SubtleButton"),
                HorizontalAlignment = HorizontalAlignment.Stretch,
                HorizontalContentAlignment = HorizontalAlignment.Left,
                Padding = new Thickness(12, 10, 12, 10),
                Margin = new Thickness(0, 4, 0, 0),
            };
            button.Click += (_, _) =>
            {
                answer = new ConflictAnswer(choice, applyAll.IsChecked == true);
                window!.Close();
            };
            var holder = new StackPanel();
            holder.Children.Add(button);
            return holder;
        }

        var choices = new StackPanel { Margin = new Thickness(0, 16, 0, 0) };
        choices.Children.Add(Choice("", "대상의 파일 덮어쓰기", ConflictChoice.Replace));
        choices.Children.Add(Choice("", "이 파일 건너뛰기", ConflictChoice.Skip));
        choices.Children.Add(Choice("", "두 파일 모두 유지 (이름에 번호 붙이기)", ConflictChoice.KeepBoth));
        body.Children.Add(choices);
        body.Children.Add(applyAll);

        window = CreateShell(owner, "파일 바꾸기 또는 건너뛰기", body, out var footer);
        AddButton(footer, "건너뛰기", false, () =>
        {
            answer = new ConflictAnswer(ConflictChoice.Skip, applyAll.IsChecked == true);
            window.Close();
        }).IsCancel = true;
        window.ShowDialog();
        return answer;
    }

    /// <summary>항목 속성 (Alt+Enter).</summary>
    public static void Properties(Window? owner, IReadOnlyList<FileItem> items, string location)
    {
        var body = new StackPanel { MinWidth = 380 };
        var header = new DockPanel { Margin = new Thickness(0, 0, 0, 16) };
        var first = items[0];
        var icon = new Image
        {
            Source = items.Count == 1 ? first.Image48 : ShellIcons.Folder(IconSize.ExtraLarge),
            Width = 48,
            Height = 48,
            Margin = new Thickness(0, 0, 16, 0),
            Stretch = Stretch.Uniform,
        };
        DockPanel.SetDock(icon, Dock.Left);
        header.Children.Add(icon);
        var name = new TextBox
        {
            Text = items.Count == 1 ? first.Name : $"{items.Count}개 항목",
            IsReadOnly = true,
            VerticalAlignment = VerticalAlignment.Center,
            FontSize = 14,
        };
        header.Children.Add(name);
        body.Children.Add(header);

        var grid = new Grid();
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(110) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });

        void Row(string label, string value)
        {
            if (string.IsNullOrEmpty(value)) return;
            grid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            var r = grid.RowDefinitions.Count - 1;
            var l = new TextBlock { Text = label, Margin = new Thickness(0, 4, 12, 4) };
            l.SetResourceReference(TextBlock.ForegroundProperty, "TextFillColorSecondaryBrush");
            var v = new TextBox
            {
                Text = value,
                IsReadOnly = true,
                BorderThickness = new Thickness(0),
                Background = Brushes.Transparent,
                Padding = new Thickness(0),
                Margin = new Thickness(0, 4, 0, 4),
                TextWrapping = TextWrapping.Wrap,
            };
            Grid.SetRow(l, r);
            Grid.SetRow(v, r);
            Grid.SetColumn(v, 1);
            grid.Children.Add(l);
            grid.Children.Add(v);
        }

        if (items.Count == 1)
        {
            Row("파일 형식:", first.TypeName);
            Row("위치:", location);
            if (first.IsFile)
                Row("크기:", $"{Format.Size(first.Size)} ({Format.Bytes((long)first.Size)})");
            if (first.Storage is { } storage)
            {
                Row("용량:", $"{Format.Size(storage.Total)} ({Format.Bytes(storage.Total)})");
                Row("사용 가능:", $"{Format.Size(storage.Free)} ({Format.Bytes(storage.Free)})");
                Row("사용 중:", Format.Size(storage.Total - storage.Free));
            }
            if (first.Device is { } device && first.IsDevice)
            {
                Row("제조업체:", device.Manufacturer ?? "");
                Row("모델:", device.Model ?? "");
                Row("배터리:", device.Battery is { } b ? $"{b}%" : "");
                Row("저장소:", $"{device.Storages.Count}개");
            }
            Row("만든 날짜:", Format.DateLong(first.Created));
            Row("수정한 날짜:", Format.DateLong(first.Modified));
        }
        else
        {
            var files = items.Count(i => i.IsFile);
            var folders = items.Count(i => i.IsFolder);
            Row("포함된 항목:", $"파일 {files}개, 폴더 {folders}개");
            Row("위치:", location);
            Row("크기:", $"{Format.Size(items.Sum(i => (long)i.Size))} (폴더 안 파일 제외)");
        }

        body.Children.Add(grid);

        var window = CreateShell(owner, items.Count == 1 ? $"{first.Name} 속성" : "속성", body, out var footer);
        AddButton(footer, "확인", true, () => window.Close()).IsCancel = true;
        window.ShowDialog();
    }
}
