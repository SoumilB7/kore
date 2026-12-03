import AppKit
import ImageIO
import KoreCore

/// Pictures read from files without holding more than they show: ImageIO reads the file as it
/// decodes, and a large picture is decoded at most `fit` pixels a side. Blocking: call it off
/// the main actor.
enum ImageRead {
    /// The picture at `url` decoded at most `fit` pixels a side, as large as it is in points;
    /// nil when it's `over` pixels or fewer (decode it whole), unreadable, or its file is past
    /// `FileCap.image`.
    static func downsampled(_ url: URL, over pixels: Int, to fit: Int) -> NSImage? {
        guard let bytes = FileBytes.size(url), bytes <= FileCap.image,
            let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
            let (width, height) = size(source), width * height > pixels
        else { return nil }
        return picture(source, fit: fit, width: width, height: height)
    }

    /// The picture at `url` at most `fit` pixels a side, at its own size in points; nil past
    /// `FileCap.image` or unreadable.
    static func fitted(_ url: URL, fit: Int) -> NSImage? {
        guard let bytes = FileBytes.size(url), bytes <= FileCap.image,
            let source = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
            let (width, height) = size(source)
        else { return nil }
        return picture(source, fit: fit, width: width, height: height)
    }

    /// The same, from bytes already read (a box file's).
    static func fitted(_ data: Data, fit: Int) -> NSImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
            let (width, height) = size(source)
        else { return nil }
        return picture(source, fit: fit, width: width, height: height)
    }

    private static func size(_ source: CGImageSource) -> (Int, Int)? {
        guard let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int,
            width > 0, height > 0
        else { return nil }
        // Turned a quarter: the picture's own width is its height.
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        return orientation >= 5 ? (height, width) : (width, height)
    }

    private static func picture(_ source: CGImageSource, fit: Int, width: Int, height: Int) -> NSImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: min(fit, max(width, height)), kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        return NSImage(cgImage: image, size: NSSize(width: width, height: height))
    }
}
