using System.IO;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using MtpExplorer.Interop;

namespace MtpExplorer.Services;

public enum IconSize
{
    Small = 16,
    Large = 32,
    ExtraLarge = 48,
    Jumbo = 256,
}

/// <summary>
/// 탐색기와 똑같은 아이콘을 쓰기 위해 Windows 시스템 이미지 목록에서 아이콘을 가져옵니다.
/// 파일은 확장자만으로(실제 파일 없이) 조회하므로 휴대폰 파일에도 쓸 수 있습니다.
/// UI 스레드에서만 호출하세요.
/// </summary>
public static class ShellIcons
{
    // SHSTOCKICONID
    public const int SIID_FOLDER = 3;
    public const int SIID_DRIVEREMOVE = 7;
    public const int SIID_DRIVEFIXED = 8;
    public const int SIID_DEVICECELLPHONE = 106;
    public const int SIID_DEVICECAMERA = 107;
    public const int SIID_DEVICEVIDEOCAMERA = 108;
    public const int SIID_DEVICEAUDIOPLAYER = 109;

    private static readonly Dictionary<(string, IconSize), ImageSource?> FileCache = new();
    private static readonly Dictionary<(int, IconSize), ImageSource?> StockCache = new();
    private static readonly Dictionary<string, string> TypeNameCache = new(StringComparer.OrdinalIgnoreCase);
    private static readonly Dictionary<int, NativeMethods.IImageList?> ImageLists = new();

    public static ImageSource? Folder(IconSize size) => ForExtension("", size, directory: true);

    public static ImageSource? ForFileName(string fileName, IconSize size)
        => ForExtension(Path.GetExtension(fileName), size, directory: false);

    public static ImageSource? ForExtension(string extension, IconSize size, bool directory = false)
    {
        var key = (directory ? "<dir>" : extension.ToLowerInvariant(), size);
        if (FileCache.TryGetValue(key, out var cached)) return cached;

        ImageSource? image = null;
        try
        {
            var info = new NativeMethods.SHFILEINFO();
            var attrs = directory ? NativeMethods.FILE_ATTRIBUTE_DIRECTORY : NativeMethods.FILE_ATTRIBUTE_NORMAL;
            var name = directory ? "folder" : "file" + extension;
            var result = NativeMethods.SHGetFileInfo(name, attrs, ref info, (uint)Marshal.SizeOf(info),
                NativeMethods.SHGFI_SYSICONINDEX | NativeMethods.SHGFI_USEFILEATTRIBUTES);
            if (result != IntPtr.Zero)
                image = FromSystemIndex(info.iIcon, size);
        }
        catch (Exception)
        {
            image = null;
        }

        FileCache[key] = image;
        return image;
    }

    public static ImageSource? Stock(int siid, IconSize size)
    {
        var key = (siid, size);
        if (StockCache.TryGetValue(key, out var cached)) return cached;

        ImageSource? image = null;
        try
        {
            var info = new NativeMethods.SHSTOCKICONINFO { cbSize = (uint)Marshal.SizeOf<NativeMethods.SHSTOCKICONINFO>() };
            if (NativeMethods.SHGetStockIconInfo(siid, NativeMethods.SHGSI_SYSICONINDEX, ref info) == 0)
                image = FromSystemIndex(info.iSysImageIndex, size);
        }
        catch (Exception)
        {
            image = null;
        }

        StockCache[key] = image;
        return image;
    }

    /// <summary>"JPG 파일", "파일 폴더" 처럼 탐색기의 ‘유형’ 열과 같은 이름.</summary>
    public static string TypeName(string fileName, bool directory)
    {
        var ext = directory ? "<dir>" : Path.GetExtension(fileName);
        if (TypeNameCache.TryGetValue(ext, out var cached)) return cached;

        string name;
        try
        {
            var info = new NativeMethods.SHFILEINFO();
            var attrs = directory ? NativeMethods.FILE_ATTRIBUTE_DIRECTORY : NativeMethods.FILE_ATTRIBUTE_NORMAL;
            NativeMethods.SHGetFileInfo(directory ? "folder" : "file" + ext, attrs, ref info,
                (uint)Marshal.SizeOf(info), NativeMethods.SHGFI_TYPENAME | NativeMethods.SHGFI_USEFILEATTRIBUTES);
            name = info.szTypeName;
        }
        catch (Exception)
        {
            name = "";
        }

        if (string.IsNullOrWhiteSpace(name))
        {
            name = directory ? "파일 폴더"
                : string.IsNullOrEmpty(ext) ? "파일"
                : $"{ext.TrimStart('.').ToUpperInvariant()} 파일";
        }

        TypeNameCache[ext] = name;
        return name;
    }

    private static ImageSource? FromSystemIndex(int index, IconSize size)
    {
        var list = GetImageList(size switch
        {
            IconSize.Small => NativeMethods.SHIL_SMALL,
            IconSize.Large => NativeMethods.SHIL_LARGE,
            IconSize.ExtraLarge => NativeMethods.SHIL_EXTRALARGE,
            _ => NativeMethods.SHIL_JUMBO,
        });
        if (list is null) return null;

        var hIcon = IntPtr.Zero;
        if (list.GetIcon(index, NativeMethods.ILD_TRANSPARENT, ref hIcon) != 0 || hIcon == IntPtr.Zero)
            return null;

        try
        {
            var source = Imaging.CreateBitmapSourceFromHIcon(hIcon, Int32Rect.Empty, BitmapSizeOptions.FromEmptyOptions());
            source.Freeze();
            return source;
        }
        finally
        {
            NativeMethods.DestroyIcon(hIcon);
        }
    }

    private static NativeMethods.IImageList? GetImageList(int which)
    {
        if (ImageLists.TryGetValue(which, out var list)) return list;
        try
        {
            var iid = NativeMethods.IID_IImageList;
            list = NativeMethods.SHGetImageList(which, ref iid, out var l) == 0 ? l : null;
        }
        catch (Exception)
        {
            list = null;
        }
        ImageLists[which] = list;
        return list;
    }
}
