using System.ComponentModel;
using System.Runtime.CompilerServices;
using Microsoft.UI.Xaml.Media;

namespace MTPBrowser;

public abstract class Observable : INotifyPropertyChanged
{
    public event PropertyChangedEventHandler? PropertyChanged;

    protected bool Set<T>(ref T field, T value, [CallerMemberName] string? name = null)
    {
        if (EqualityComparer<T>.Default.Equals(field, value)) return false;
        field = value;
        PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(name));
        return true;
    }

    protected void Raise(string name) => PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(name));
}

/// <summary>Where the browser is: a folder on a device, or Home (DeviceId == null).</summary>
public sealed record Location(string? DeviceId, string Path, string Title)
{
    public static readonly Location Home = new(null, "", "홈");
    public bool IsHome => DeviceId is null;
    public bool IsDeviceRoot => DeviceId is not null && Path == "\\";
    public bool Same(Location? o) => o is not null && o.DeviceId == DeviceId && string.Equals(o.Path, Path, StringComparison.OrdinalIgnoreCase);
}

public enum ItemKind { File, Folder, Storage }

public sealed class FileItem : Observable
{
    public FileItem(string deviceId, string name, string path, ItemKind kind, ulong size, DateTime? modified)
    {
        DeviceId = deviceId;
        Name = name;
        Path = path;
        Kind = kind;
        Size = size;
        Modified = modified;
        TypeText = kind switch
        {
            ItemKind.Storage => "휴대 기기 저장소",
            ItemKind.Folder => "파일 폴더",
            _ => ShellIcons.TypeName(name),
        };
        SmallIcon = ShellIcons.Get(this, small: true);
        largeIcon = ShellIcons.Get(this, small: false);
    }

    public string DeviceId { get; }
    public string Name { get; }
    public string Path { get; }
    public ItemKind Kind { get; }
    public ulong Size { get; }
    public DateTime? Modified { get; }
    public string TypeText { get; }
    public string? DeviceName { get; init; }

    public bool IsFolder => Kind != ItemKind.File;
    public string Extension => System.IO.Path.GetExtension(Name).ToLowerInvariant();
    public string SizeText => Kind == ItemKind.File ? Format.SizeKB(Size) : "";
    public string ModifiedText => Modified is DateTime d && d.Year > 1971 ? d.ToString("yyyy-MM-dd tt h:mm") : "";

    public bool HasThumbnail => Kind == ItemKind.File && Format.IsMedia(Extension);
    public bool ThumbnailRequested { get; set; }

    public ImageSource? SmallIcon { get; }

    private ImageSource? largeIcon;
    public ImageSource? LargeIcon
    {
        get => largeIcon;
        set => Set(ref largeIcon, value);
    }

    private double tileSize = 96;
    public double TileSize
    {
        get => tileSize;
        set { if (Set(ref tileSize, value)) Raise(nameof(TileWidth)); }
    }
    public double TileWidth => tileSize + 28;

    public string Subtitle => Kind == ItemKind.Storage ? DeviceName ?? "" : "";
}

public sealed class NavItem
{
    public NavItem(string text, string glyph, Location? location, int indent, bool isDevice = false)
    {
        Text = text;
        Glyph = glyph;
        Location = location;
        Indent = new Microsoft.UI.Xaml.Thickness(12 + indent * 16, 0, 8, 0);
        IsDevice = isDevice;
    }

    public string Text { get; }
    public string Glyph { get; }
    public Location? Location { get; }
    public Microsoft.UI.Xaml.Thickness Indent { get; }
    public bool IsDevice { get; }
    public string? DeviceId { get; init; }
    public string? Tip { get; init; }
}

public sealed class Crumb
{
    public Crumb(string title, Location location) { Title = title; Location = location; }
    public string Title { get; }
    public Location Location { get; }
    public override string ToString() => Title;
}

public static class Format
{
    static readonly string[] media = { ".jpg", ".jpeg", ".png", ".heic", ".heif", ".gif", ".bmp", ".webp", ".dng",
        ".mp4", ".mov", ".3gp", ".mkv", ".avi", ".webm" };

    public static bool IsMedia(string ext) => media.Contains(ext);

    /// <summary>Explorer-style size column: always in KB, rounded up.</summary>
    public static string SizeKB(ulong bytes) => bytes == 0 ? "0KB" : $"{(bytes + 1023) / 1024:N0}KB";

    public static string Size(double bytes)
    {
        string[] u = { "바이트", "KB", "MB", "GB", "TB" };
        int i = 0;
        while (bytes >= 1024 && i < u.Length - 1) { bytes /= 1024; i++; }
        return i == 0 ? $"{bytes:N0}{u[i]}" : $"{bytes:0.##}{u[i]}";
    }

    public static string Remaining(double seconds)
    {
        if (double.IsNaN(seconds) || double.IsInfinity(seconds)) return "계산 중...";
        if (seconds < 5) return "몇 초";
        if (seconds < 60) return $"약 {Math.Ceiling(seconds)}초";
        if (seconds < 3600) return $"약 {Math.Ceiling(seconds / 60)}분";
        int h = (int)(seconds / 3600), m = (int)Math.Round(seconds % 3600 / 60);
        return m > 0 ? $"약 {h}시간 {m}분" : $"약 {h}시간";
    }
}
