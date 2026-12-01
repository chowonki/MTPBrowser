using System.IO;
using System.Windows.Media;
using MtpExplorer.Services;
using MtpExplorer.ViewModels;

namespace MtpExplorer.Models;

public enum ItemKind
{
    Device,
    Storage,
    Folder,
    File,
}

/// <summary>탐색기 목록에 보이는 한 항목 (기기, 저장소, 폴더, 파일).</summary>
public sealed class FileItem : ObservableObject
{
    private static readonly HashSet<string> ImageExtensions = new(StringComparer.OrdinalIgnoreCase)
    {
        ".jpg", ".jpeg", ".png", ".gif", ".bmp", ".webp", ".heic", ".heif", ".tif", ".tiff", ".dng", ".avif",
    };

    private static readonly HashSet<string> VideoExtensions = new(StringComparer.OrdinalIgnoreCase)
    {
        ".mp4", ".mov", ".m4v", ".3gp", ".3g2", ".mkv", ".avi", ".webm", ".wmv",
    };

    private string _name;
    private ImageSource? _thumbnail;
    private bool _isEditing;
    private string _editName = "";
    private bool _isCut;
    private string? _typeName;

    public FileItem(ItemKind kind, string name, string deviceId, string? path)
    {
        Kind = kind;
        _name = name;
        DeviceId = deviceId;
        Path = path;
    }

    public ItemKind Kind { get; }
    public string DeviceId { get; }

    /// <summary>기기 안의 전체 경로(예: \내장 메모리\DCIM). 기기 자체는 null.</summary>
    public string? Path { get; private set; }

    public string Name
    {
        get => _name;
        private set
        {
            if (Set(ref _name, value))
            {
                _typeName = null;
                OnPropertyChanged(nameof(TypeName));
            }
        }
    }

    public ulong Size { get; init; }
    public DateTime? Modified { get; init; }
    public DateTime? Created { get; init; }

    /// <summary>MediaDevices 라이브러리의 원본 정보(파일·폴더일 때).</summary>
    public MediaDevices.MediaFileSystemInfo? Info { get; init; }

    public DeviceEntry? Device { get; init; }
    public StorageEntry? Storage { get; init; }

    public bool IsContainer => Kind != ItemKind.File;
    public bool IsFolder => Kind == ItemKind.Folder;
    public bool IsFile => Kind == ItemKind.File;
    public bool IsStorage => Kind == ItemKind.Storage;
    public bool IsDevice => Kind == ItemKind.Device;

    /// <summary>이름 바꾸기·삭제·복사 같은 파일 작업 대상이 될 수 있는지.</summary>
    public bool IsFileSystemItem => Kind is ItemKind.Folder or ItemKind.File;

    public string Extension => IsFile ? System.IO.Path.GetExtension(Name) : "";
    public bool IsImage => IsFile && ImageExtensions.Contains(Extension);
    public bool IsVideo => IsFile && VideoExtensions.Contains(Extension);
    public bool HasThumbnailSource => IsImage || IsVideo;

    public string TypeName => _typeName ??= Kind switch
    {
        ItemKind.Device => "휴대용 장치",
        ItemKind.Storage => Storage?.Removable == true ? "이동식 저장소" : "내장 저장소",
        ItemKind.Folder => ShellIcons.TypeName(Name, directory: true),
        _ => ShellIcons.TypeName(Name, directory: false),
    };

    public string SizeText => IsFile ? Format.SizeKb(Size) : "";
    public string ModifiedText => Format.Date(Modified);

    /// <summary>타일 보기 두 번째 줄.</summary>
    public string DetailLine => Kind switch
    {
        ItemKind.Storage => Storage?.UsageText ?? "",
        ItemKind.Device => Device?.Problem is null ? $"저장소 {Device?.Storages.Count ?? 0}개" : "연결 확인 필요",
        ItemKind.File => Format.Size(Size),
        _ => ModifiedText,
    };

    public bool ShowUsageBar => Kind == ItemKind.Storage && (Storage?.Total ?? 0) > 0;

    // ── 아이콘 ──────────────────────────────────────────────

    public ImageSource? Icon16 => GetIcon(IconSize.Small);
    public ImageSource? Icon32 => GetIcon(IconSize.Large);
    public ImageSource? Icon48 => GetIcon(IconSize.ExtraLarge);
    public ImageSource? Icon256 => GetIcon(IconSize.Jumbo);

    public ImageSource? Thumbnail
    {
        get => _thumbnail;
        set
        {
            if (Set(ref _thumbnail, value))
            {
                OnPropertyChanged(nameof(Image48));
                OnPropertyChanged(nameof(Image256));
                OnPropertyChanged(nameof(HasThumbnail));
            }
        }
    }

    public bool HasThumbnail => _thumbnail is not null;

    /// <summary>새로 고침 후 선택을 되살릴 때 쓰는 표시.</summary>
    public bool IsSelectedHint { get; set; }
    public bool ThumbnailRequested { get; set; }

    /// <summary>보통 아이콘·타일 보기용(사진이면 미리 보기).</summary>
    public ImageSource? Image48 => _thumbnail ?? Icon48;

    /// <summary>큰 아이콘·아주 큰 아이콘용.</summary>
    public ImageSource? Image256 => _thumbnail ?? Icon256;

    private ImageSource? GetIcon(IconSize size) => Kind switch
    {
        ItemKind.Device => ShellIcons.Stock(Device?.StockIconId ?? ShellIcons.SIID_DEVICECELLPHONE, size),
        ItemKind.Storage => ShellIcons.Stock(Storage?.Removable == true ? ShellIcons.SIID_DRIVEREMOVE : ShellIcons.SIID_DRIVEFIXED, size),
        ItemKind.Folder => ShellIcons.Folder(size),
        _ => ShellIcons.ForFileName(Name, size),
    };

    // ── 이름 바꾸기 / 잘라내기 상태 ───────────────────────────

    public bool IsEditing { get => _isEditing; set => Set(ref _isEditing, value); }
    public string EditName { get => _editName; set => Set(ref _editName, value); }

    /// <summary>잘라내기 된 항목은 탐색기처럼 흐리게 보입니다.</summary>
    public bool IsCut { get => _isCut; set => Set(ref _isCut, value); }

    private bool _isDropTarget;

    /// <summary>끌어 놓기 중에 이 폴더 위에 있을 때 강조.</summary>
    public bool IsDropTarget { get => _isDropTarget; set => Set(ref _isDropTarget, value); }

    public void ApplyRename(string newName)
    {
        if (Path is not null)
        {
            var parent = PathUtil.Parent(Path);
            Path = PathUtil.Combine(parent, newName);
            OnPropertyChanged(nameof(Path));
        }
        Name = newName;
        OnPropertyChanged(nameof(Extension));
        OnPropertyChanged(nameof(Icon16));
        OnPropertyChanged(nameof(Icon32));
        OnPropertyChanged(nameof(Icon48));
        OnPropertyChanged(nameof(Icon256));
        OnPropertyChanged(nameof(Image48));
        OnPropertyChanged(nameof(Image256));
    }

    public override string ToString() => Name;
}

public static class PathUtil
{
    public const char Separator = '\\';

    public static string Combine(string parent, string name)
        => parent.TrimEnd(Separator) + Separator + name;

    public static string Parent(string path)
    {
        var trimmed = path.TrimEnd(Separator);
        var i = trimmed.LastIndexOf(Separator);
        return i <= 0 ? Separator.ToString() : trimmed[..i];
    }

    public static string FileName(string path)
    {
        var trimmed = path.TrimEnd(Separator);
        var i = trimmed.LastIndexOf(Separator);
        return i < 0 ? trimmed : trimmed[(i + 1)..];
    }

    public static bool IsSameOrInside(string path, string ancestor)
    {
        var p = path.TrimEnd(Separator);
        var a = ancestor.TrimEnd(Separator);
        return string.Equals(p, a, StringComparison.OrdinalIgnoreCase)
            || p.StartsWith(a + Separator, StringComparison.OrdinalIgnoreCase);
    }

    private static readonly char[] Invalid = { '\\', '/', ':', '*', '?', '"', '<', '>', '|' };

    /// <summary>탐색기와 같은 파일 이름 규칙.</summary>
    public static string? ValidateName(string name)
    {
        if (string.IsNullOrWhiteSpace(name)) return "이름을 입력하세요.";
        if (name.IndexOfAny(Invalid) >= 0) return "파일 이름에는 다음 문자를 사용할 수 없습니다.\n\\ / : * ? \" < > |";
        if (name.Trim() is "." or "..") return "이 이름은 사용할 수 없습니다.";
        return null;
    }

    /// <summary>"사진.jpg" → "사진 (2).jpg" 처럼 겹치지 않는 이름.</summary>
    public static string UniqueName(string name, Func<string, bool> exists, bool isFile)
    {
        if (!exists(name)) return name;
        var stem = isFile ? System.IO.Path.GetFileNameWithoutExtension(name) : name;
        var ext = isFile ? System.IO.Path.GetExtension(name) : "";
        for (var i = 2; i < 10000; i++)
        {
            var candidate = $"{stem} ({i}){ext}";
            if (!exists(candidate)) return candidate;
        }
        return $"{stem} ({Guid.NewGuid():N}){ext}";
    }

    public static string SafeLocalName(string name)
    {
        foreach (var c in System.IO.Path.GetInvalidFileNameChars())
            name = name.Replace(c, '_');
        return string.IsNullOrWhiteSpace(name) ? "이름 없음" : name;
    }
}
