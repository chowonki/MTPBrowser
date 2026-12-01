using System.IO;
using System.Windows;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using MediaDevices;
using MtpExplorer.Models;

namespace MtpExplorer.Services;

/// <summary>
/// 화면에 보이는 사진·동영상의 미리 보기를 휴대폰에서 하나씩 가져옵니다.
/// 가장 최근에 요청한 것(지금 보고 있는 곳)을 먼저 처리합니다.
/// </summary>
public sealed class ThumbnailLoader
{
    public static ThumbnailLoader Instance { get; } = new();

    private const int MaxCache = 3000;
    private const long FullImageFallbackLimit = 6 * 1024 * 1024;

    private readonly object _lock = new();
    private readonly List<FileItem> _queue = new();
    private readonly Dictionary<string, ImageSource> _cache = new();
    private readonly LinkedList<string> _lru = new();
    private readonly SemaphoreSlim _signal = new(0);
    private bool _running;

    public void Request(FileItem item)
    {
        if (item.ThumbnailRequested || !item.HasThumbnailSource || item.Path is null) return;
        item.ThumbnailRequested = true;

        var key = Key(item);
        lock (_lock)
        {
            if (_cache.TryGetValue(key, out var cached))
            {
                item.Thumbnail = cached;
                return;
            }
            _queue.Add(item);
        }
        _signal.Release();
        EnsureRunning();
    }

    /// <summary>다른 폴더로 이동하면 남은 요청을 버립니다.</summary>
    public void Clear()
    {
        lock (_lock)
        {
            foreach (var item in _queue) item.ThumbnailRequested = false;
            _queue.Clear();
        }
    }

    private static string Key(FileItem item)
        => $"{item.DeviceId}|{item.Path}|{item.Size}|{item.Modified?.Ticks}";

    private void EnsureRunning()
    {
        lock (_lock)
        {
            if (_running) return;
            _running = true;
        }
        _ = Task.Run(WorkerAsync);
    }

    private async Task WorkerAsync()
    {
        while (true)
        {
            await _signal.WaitAsync().ConfigureAwait(false);
            FileItem? item;
            lock (_lock)
            {
                if (_queue.Count == 0) continue;
                item = _queue[^1];
                _queue.RemoveAt(_queue.Count - 1);
            }

            try
            {
                var image = await LoadAsync(item).ConfigureAwait(false);
                if (image is null) continue;
                var key = Key(item);
                lock (_lock)
                {
                    _cache[key] = image;
                    _lru.AddLast(key);
                    while (_lru.Count > MaxCache)
                    {
                        _cache.Remove(_lru.First!.Value);
                        _lru.RemoveFirst();
                    }
                }
                _ = Application.Current?.Dispatcher.BeginInvoke(() => item.Thumbnail = image);
            }
            catch (Exception)
            {
                // 미리 보기를 못 만들면 파일 형식 아이콘을 그대로 둡니다.
            }
        }
    }

    private static async Task<ImageSource?> LoadAsync(FileItem item)
    {
        var device = DeviceManager.Instance.Find(item.DeviceId);
        if (device is null || item.Path is null) return null;

        var bytes = await device.RunAsync(md =>
        {
            try
            {
                var info = item.Info as MediaFileInfo ?? md.GetFileInfo(item.Path);
                using var stream = info.OpenThumbnail();
                using var ms = new MemoryStream();
                stream.CopyTo(ms);
                if (ms.Length > 0) return ms.ToArray();
            }
            catch (Exception)
            {
                // 썸네일이 없는 파일
            }

            if (item.IsImage && item.Size > 0 && item.Size <= FullImageFallbackLimit)
            {
                using var ms = new MemoryStream();
                md.DownloadFile(item.Path, ms);
                return ms.ToArray();
            }
            return null;
        }).ConfigureAwait(false);

        return bytes is null ? null : ImageDecoder.Decode(bytes, 256);
    }
}

public static class ImageDecoder
{
    /// <summary>사진 방향(EXIF)을 반영해 지정한 크기 안으로 줄여 디코딩합니다. 어느 스레드에서나 호출할 수 있습니다.</summary>
    public static BitmapSource? Decode(byte[] bytes, int maxSize)
    {
        try
        {
            ushort orientation = 1;
            int pixelWidth = 0, pixelHeight = 0;
            using (var probe = new MemoryStream(bytes))
            {
                var frame = BitmapFrame.Create(probe, BitmapCreateOptions.DelayCreation | BitmapCreateOptions.IgnoreColorProfile,
                    BitmapCacheOption.None);
                pixelWidth = frame.PixelWidth;
                pixelHeight = frame.PixelHeight;
                if (frame.Metadata is BitmapMetadata meta)
                {
                    try
                    {
                        if (meta.GetQuery("System.Photo.Orientation") is ushort o) orientation = o;
                    }
                    catch (Exception)
                    {
                        // 방향 정보 없음
                    }
                }
            }

            var image = new BitmapImage();
            image.BeginInit();
            image.CacheOption = BitmapCacheOption.OnLoad;
            image.CreateOptions = BitmapCreateOptions.IgnoreColorProfile;
            image.StreamSource = new MemoryStream(bytes);
            if (pixelWidth >= pixelHeight && pixelWidth > maxSize) image.DecodePixelWidth = maxSize;
            else if (pixelHeight > pixelWidth && pixelHeight > maxSize) image.DecodePixelHeight = maxSize;
            image.EndInit();
            image.Freeze();

            BitmapSource result = image;
            var angle = orientation switch { 3 => 180, 6 => 90, 8 => 270, _ => 0 };
            if (angle != 0)
            {
                var rotated = new TransformedBitmap(image, new RotateTransform(angle));
                rotated.Freeze();
                result = rotated;
            }
            return result;
        }
        catch (Exception)
        {
            return null;
        }
    }
}
