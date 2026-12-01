using System.Runtime.InteropServices;
using System.Runtime.InteropServices.WindowsRuntime;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;

namespace MTPBrowser;

/// <summary>Real Explorer icons and type names for file extensions (no file needs to exist).</summary>
public static class ShellIcons
{
    private static readonly Dictionary<string, ImageSource?> cache = new();
    private static readonly Dictionary<string, string> types = new();

    public static ImageSource? Get(FileItem item, bool small)
    {
        string key = item.Kind switch
        {
            ItemKind.Storage => "<storage>",
            ItemKind.Folder => "<folder>",
            _ => item.Extension,
        } + (small ? "|s" : "|l");
        if (cache.TryGetValue(key, out var img)) return img;
        try
        {
            img = item.Kind == ItemKind.Storage
                ? FromStock(small)
                : Load(item.Kind == ItemKind.Folder ? "folder" : "file" + item.Extension,
                       item.Kind == ItemKind.Folder ? FILE_ATTRIBUTE_DIRECTORY : FILE_ATTRIBUTE_NORMAL, small);
        }
        catch (Exception e)
        {
            Log.Write("icon failed: " + e.Message);
            img = null;
        }
        cache[key] = img;
        return img;
    }

    public static string TypeName(string name)
    {
        string ext = Path.GetExtension(name).ToLowerInvariant();
        if (types.TryGetValue(ext, out var t)) return t;
        var info = new SHFILEINFO();
        SHGetFileInfo("file" + ext, FILE_ATTRIBUTE_NORMAL, ref info, (uint)Marshal.SizeOf<SHFILEINFO>(),
            SHGFI_TYPENAME | SHGFI_USEFILEATTRIBUTES);
        t = string.IsNullOrWhiteSpace(info.szTypeName)
            ? (ext.Length > 1 ? ext[1..].ToUpperInvariant() + " 파일" : "파일")
            : info.szTypeName;
        types[ext] = t;
        return t;
    }

    private static ImageSource? Load(string fakePath, uint attributes, bool small)
    {
        var info = new SHFILEINFO();
        SHGetFileInfo(fakePath, attributes, ref info, (uint)Marshal.SizeOf<SHFILEINFO>(),
            SHGFI_SYSICONINDEX | SHGFI_USEFILEATTRIBUTES);
        return FromImageList(info.iIcon, small);
    }

    private static ImageSource? FromStock(bool small)
    {
        // Portable-device drive icon from the system stock icons.
        var sii = new SHSTOCKICONINFO { cbSize = (uint)Marshal.SizeOf<SHSTOCKICONINFO>() };
        if (SHGetStockIconInfo(SIID_DRIVEREMOVE, SHGSI_SYSICONINDEX, ref sii) != 0) return null;
        return FromImageList(sii.iSysImageIndex, small);
    }

    private static ImageSource? FromImageList(int index, bool small)
    {
        var iid = typeof(IImageList).GUID;
        if (SHGetImageList(small ? SHIL_SMALL : SHIL_JUMBO, ref iid, out var list) != 0 || list is null) return null;
        if (list.GetIcon(index, ILD_TRANSPARENT, out var hicon) != 0 || hicon == IntPtr.Zero) return null;
        try { return ToBitmap(hicon); }
        finally { DestroyIcon(hicon); }
    }

    private static WriteableBitmap? ToBitmap(IntPtr hicon)
    {
        if (!GetIconInfo(hicon, out var ii)) return null;
        try
        {
            var bm = new BITMAP();
            GetObject(ii.hbmColor, Marshal.SizeOf<BITMAP>(), ref bm);
            int w = bm.bmWidth, h = bm.bmHeight;
            if (w <= 0 || h <= 0) return null;
            var bmi = new BITMAPINFOHEADER
            {
                biSize = (uint)Marshal.SizeOf<BITMAPINFOHEADER>(),
                biWidth = w,
                biHeight = -h,
                biPlanes = 1,
                biBitCount = 32,
            };
            var pixels = new byte[w * h * 4];
            IntPtr hdc = GetDC(IntPtr.Zero);
            try { GetDIBits(hdc, ii.hbmColor, 0, (uint)h, pixels, ref bmi, 0); }
            finally { ReleaseDC(IntPtr.Zero, hdc); }

            bool hasAlpha = false;
            for (int i = 3; i < pixels.Length; i += 4) if (pixels[i] != 0) { hasAlpha = true; break; }
            for (int i = 0; i < pixels.Length; i += 4)
            {
                if (!hasAlpha) { pixels[i + 3] = 255; continue; }
                int a = pixels[i + 3];
                pixels[i] = (byte)(pixels[i] * a / 255);
                pixels[i + 1] = (byte)(pixels[i + 1] * a / 255);
                pixels[i + 2] = (byte)(pixels[i + 2] * a / 255);
            }
            var wb = new WriteableBitmap(w, h);
            using (var s = wb.PixelBuffer.AsStream()) s.Write(pixels, 0, pixels.Length);
            wb.Invalidate();
            return wb;
        }
        finally
        {
            if (ii.hbmColor != IntPtr.Zero) DeleteObject(ii.hbmColor);
            if (ii.hbmMask != IntPtr.Zero) DeleteObject(ii.hbmMask);
        }
    }

    // MARK: Win32

    private const uint FILE_ATTRIBUTE_DIRECTORY = 0x10, FILE_ATTRIBUTE_NORMAL = 0x80;
    private const uint SHGFI_TYPENAME = 0x400, SHGFI_USEFILEATTRIBUTES = 0x10, SHGFI_SYSICONINDEX = 0x4000;
    private const int SHIL_SMALL = 1, SHIL_JUMBO = 4, ILD_TRANSPARENT = 1;
    private const uint SHGSI_SYSICONINDEX = 0x4000;
    private const int SIID_DRIVEREMOVE = 7;

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct SHFILEINFO
    {
        public IntPtr hIcon;
        public int iIcon;
        public uint dwAttributes;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)] public string szDisplayName;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 80)] public string szTypeName;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct SHSTOCKICONINFO
    {
        public uint cbSize;
        public IntPtr hIcon;
        public int iSysImageIndex;
        public int iIcon;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)] public string szPath;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct ICONINFO
    {
        public bool fIcon;
        public int xHotspot, yHotspot;
        public IntPtr hbmMask, hbmColor;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct BITMAP
    {
        public int bmType, bmWidth, bmHeight, bmWidthBytes;
        public ushort bmPlanes, bmBitsPixel;
        public IntPtr bmBits;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct BITMAPINFOHEADER
    {
        public uint biSize;
        public int biWidth, biHeight;
        public ushort biPlanes, biBitCount;
        public uint biCompression, biSizeImage;
        public int biXPelsPerMeter, biYPelsPerMeter;
        public uint biClrUsed, biClrImportant;
    }

    [ComImport, Guid("46EB5926-582E-4017-9FDF-E8998DAA0950"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    private interface IImageList
    {
        [PreserveSig] int Add(IntPtr hbmImage, IntPtr hbmMask, out int pi);
        [PreserveSig] int ReplaceIcon(int i, IntPtr hicon, out int pi);
        [PreserveSig] int SetOverlayImage(int iImage, int iOverlay);
        [PreserveSig] int Replace(int i, IntPtr hbmImage, IntPtr hbmMask);
        [PreserveSig] int AddMasked(IntPtr hbmImage, int crMask, out int pi);
        [PreserveSig] int Draw(IntPtr pimldp);
        [PreserveSig] int Remove(int i);
        [PreserveSig] int GetIcon(int i, int flags, out IntPtr picon);
    }

    [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
    private static extern IntPtr SHGetFileInfo(string pszPath, uint attr, ref SHFILEINFO psfi, uint cb, uint flags);

    [DllImport("shell32.dll")]
    private static extern int SHGetImageList(int iImageList, ref Guid riid, out IImageList ppv);

    [DllImport("shell32.dll")]
    private static extern int SHGetStockIconInfo(int siid, uint flags, ref SHSTOCKICONINFO psii);

    [DllImport("user32.dll")] private static extern bool GetIconInfo(IntPtr hIcon, out ICONINFO info);
    [DllImport("user32.dll")] private static extern bool DestroyIcon(IntPtr hIcon);
    [DllImport("user32.dll")] private static extern IntPtr GetDC(IntPtr hwnd);
    [DllImport("user32.dll")] private static extern int ReleaseDC(IntPtr hwnd, IntPtr hdc);
    [DllImport("gdi32.dll")] private static extern int GetObject(IntPtr h, int c, ref BITMAP bm);
    [DllImport("gdi32.dll")] private static extern bool DeleteObject(IntPtr h);
    [DllImport("gdi32.dll")]
    private static extern int GetDIBits(IntPtr hdc, IntPtr hbm, uint start, uint lines, byte[] bits, ref BITMAPINFOHEADER bmi, uint usage);
}
