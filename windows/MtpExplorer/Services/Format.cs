using System.Globalization;

namespace MtpExplorer.Services;

public static class Format
{
    private static readonly string[] Units = { "바이트", "KB", "MB", "GB", "TB" };

    /// <summary>상태 표시줄·속성 창처럼 "3.21MB", "512바이트" 형식.</summary>
    public static string Size(long bytes)
    {
        if (bytes < 1024) return $"{Math.Max(bytes, 0)}바이트";
        double value = bytes;
        var unit = 0;
        while (value >= 1024 && unit < Units.Length - 1)
        {
            value /= 1024;
            unit++;
        }
        // 탐색기는 유효 숫자 3자리로 표시합니다 (1.23MB, 12.3MB, 123MB).
        var text = value >= 100 ? Math.Floor(value).ToString("0", CultureInfo.CurrentCulture)
            : value >= 10 ? (Math.Floor(value * 10) / 10).ToString("0.#", CultureInfo.CurrentCulture)
            : (Math.Floor(value * 100) / 100).ToString("0.##", CultureInfo.CurrentCulture);
        return text + Units[unit];
    }

    public static string Size(ulong bytes) => Size(bytes > long.MaxValue ? long.MaxValue : (long)bytes);

    /// <summary>자세히 보기의 ‘크기’ 열처럼 KB 단위로 올림: "1,234KB".</summary>
    public static string SizeKb(ulong bytes)
    {
        var kb = (bytes + 1023) / 1024;
        if (bytes > 0 && kb == 0) kb = 1;
        return kb.ToString("#,0", CultureInfo.CurrentCulture) + "KB";
    }

    /// <summary>"2026-12-01 오후 3:21"</summary>
    public static string Date(DateTime? date)
        => date is { } d && d.Year > 1971 ? d.ToString("g", CultureInfo.CurrentCulture) : "";

    public static string DateLong(DateTime? date)
        => date is { } d && d.Year > 1971 ? d.ToString("yyyy'년' M'월' d'일' dddd, tt h:mm:ss", CultureInfo.CurrentCulture) : "";

    public static string Bytes(long bytes) => $"{bytes.ToString("#,0", CultureInfo.CurrentCulture)}바이트";

    public static string Duration(TimeSpan span)
    {
        if (span.TotalSeconds < 1) return "1초 미만";
        if (span.TotalMinutes < 1) return $"약 {Math.Ceiling(span.TotalSeconds)}초";
        if (span.TotalHours < 1) return $"약 {(int)span.TotalMinutes}분 {span.Seconds}초";
        return $"약 {(int)span.TotalHours}시간 {span.Minutes}분";
    }

    public static string Speed(double bytesPerSecond) => Size((long)bytesPerSecond) + "/s";
}
