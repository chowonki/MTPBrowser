using System.Globalization;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Data;
using System.Windows.Media;

namespace MtpExplorer.Views;

public sealed class InverseBoolToVisibilityConverter : IValueConverter
{
    public object Convert(object value, Type targetType, object parameter, CultureInfo culture)
        => value is true ? Visibility.Collapsed : Visibility.Visible;

    public object ConvertBack(object value, Type targetType, object parameter, CultureInfo culture)
        => throw new NotSupportedException();
}

public sealed class NullToVisibilityConverter : IValueConverter
{
    /// <summary>false: 값이 있으면 보임. true: 값이 없으면 보임.</summary>
    public bool Inverse { get; set; }

    public object Convert(object? value, Type targetType, object parameter, CultureInfo culture)
    {
        var has = value is not null && (value is not string s || s.Length > 0);
        return has ^ Inverse ? Visibility.Visible : Visibility.Collapsed;
    }

    public object ConvertBack(object value, Type targetType, object parameter, CultureInfo culture)
        => throw new NotSupportedException();
}

/// <summary>트리 깊이에 맞게 들여쓰기.</summary>
public sealed class TreeIndentConverter : IValueConverter
{
    public double Indent { get; set; } = 14;

    public object Convert(object value, Type targetType, object parameter, CultureInfo culture)
    {
        var level = 0;
        if (value is DependencyObject item)
        {
            var parent = ItemsControl.ItemsControlFromItemContainer(item);
            while (parent is TreeViewItem tvi)
            {
                level++;
                parent = ItemsControl.ItemsControlFromItemContainer(tvi);
            }
        }
        return new Thickness(4 + level * Indent, 0, 4, 0);
    }

    public object ConvertBack(object value, Type targetType, object parameter, CultureInfo culture)
        => throw new NotSupportedException();
}

/// <summary>0~1 비율 → 사용량 막대 너비 (ConverterParameter = 전체 너비).</summary>
public sealed class FractionToWidthConverter : IValueConverter
{
    public object Convert(object value, Type targetType, object parameter, CultureInfo culture)
    {
        var fraction = value is double d ? d : 0;
        var total = parameter is string s && double.TryParse(s, NumberStyles.Float, CultureInfo.InvariantCulture, out var t) ? t : 100;
        return Math.Max(0, fraction * total);
    }

    public object ConvertBack(object value, Type targetType, object parameter, CultureInfo culture)
        => throw new NotSupportedException();
}

/// <summary>
/// 최대화 버튼에 스냅 레이아웃을 띄우려면 WM_NCHITTEST로 HTMAXBUTTON을 돌려줘야 하는데,
/// 그러면 WPF가 마우스 오버를 모르므로 이 속성으로 대신 표시합니다.
/// </summary>
public static class CaptionHover
{
    public static readonly DependencyProperty IsHoveredProperty = DependencyProperty.RegisterAttached(
        "IsHovered", typeof(bool), typeof(CaptionHover), new PropertyMetadata(false));

    public static bool GetIsHovered(DependencyObject o) => (bool)o.GetValue(IsHoveredProperty);
    public static void SetIsHovered(DependencyObject o, bool value) => o.SetValue(IsHoveredProperty, value);
}

public static class VisualTreeUtil
{
    public static T? FindAncestor<T>(DependencyObject? d) where T : DependencyObject
    {
        while (d is not null)
        {
            if (d is T t) return t;
            d = d is Visual or System.Windows.Media.Media3D.Visual3D ? VisualTreeHelper.GetParent(d) : LogicalTreeHelper.GetParent(d);
        }
        return null;
    }

    public static T? FindDescendant<T>(DependencyObject? d, string? name = null) where T : FrameworkElement
    {
        if (d is null) return null;
        var count = VisualTreeHelper.GetChildrenCount(d);
        for (var i = 0; i < count; i++)
        {
            var child = VisualTreeHelper.GetChild(d, i);
            if (child is T t && (name is null || t.Name == name)) return t;
            var found = FindDescendant<T>(child, name);
            if (found is not null) return found;
        }
        return null;
    }
}
