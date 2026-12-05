import AppKit
import ImageIO
import KoreCore

/// Every picture the Mac draws from a file or from bytes is decoded here, never whole by
/// `NSImage(contentsOf:)` / `NSImage(data:)`: a 389 KB PNG can say 20000 × 20000 and take 1.6 GB
/// once decoded. Its size comes from the header first, and only as many pixels as it's shown at
/// are decoded (ImageIO's thumbnail decode, which streams the file), never past `maxPixels`.
enum ImageDecode {
    /// The most pixels one picture is ever decoded to: a 48 MP phone photo whole, 200 MB at most.
    static let maxPixels = 50_000_000

    /// A source that doesn't keep what it decodes. Files come as `FileBytes` reads them, never
    /// by URL (a FIFO named `.png` would hold the thread).
    static func source(_ data: Data) -> CGImageSource? {
        CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
    }

    /// Its pixel size from the header alone, turned as it's shown (EXIF orientations 5–8 swap
    /// the sides); nil when it isn't a picture ImageIO reads.
    static func pixels(_ source: CGImageSource) -> CGSize? {
        guard CGImageSourceGetCount(source) > 0,
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int,
            width > 0, height > 0
        else { return nil }
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        return orientation >= 5 && orientation <= 8 ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
    }

    /// The longest side to decode for at most `side` pixels on the longest side, within
    /// `maxPixels`, never past the picture's own.
    static func side(_ side: Int, of pixels: CGSize) -> Int {
        let long = max(pixels.width, pixels.height)
        let fit = min(1, CGFloat(side) / long, (CGFloat(maxPixels) / (pixels.width * pixels.height)).squareRoot())
        return max(1, Int((long * fit).rounded(.down)))
    }

    /// Decoded, upright, with at most `side` pixels on its longest side (and `maxPixels` in all).
    /// Whole and already upright: decoded as it is, which skips the thumbnail's scaling pass.
    static func decode(_ source: CGImageSource, pixels: CGSize, side: Int) -> CGImage? {
        let wanted = Self.side(side, of: pixels)
        if wanted >= Int(max(pixels.width, pixels.height)), upright(source) {
            return CGImageSourceCreateImageAtIndex(
                source, 0, [kCGImageSourceShouldCacheImmediately: true, kCGImageSourceShouldCache: false] as CFDictionary)
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true, kCGImageSourceShouldCache: false,
            kCGImageSourceThumbnailMaxPixelSize: wanted,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    private static func upright(_ source: CGImageSource) -> Bool {
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        return (properties?[kCGImagePropertyOrientation] as? Int ?? 1) == 1
    }

    /// The most pixels across any screen: what a picture shown fitted can use.
    @MainActor static var screenSide: Int {
        let sides = NSScreen.screens.map { max($0.frame.width, $0.frame.height) * $0.backingScaleFactor }
        return Int(sides.max() ?? 3840)
    }

    /// Decoded to at most `side` pixels on its longest side, sized in points as its full pixels
    /// (so layouts that size by it are as before); nil when it isn't a picture.
    static func image(_ data: Data, side: Int) -> NSImage? {
        guard let source = source(data) else { return nil }
        return image(source, side: side)
    }

    /// A file, read as `FileBytes` reads one (never a FIFO or a device; up to `FileCap.image`,
    /// mapped, so only what's decoded is read in).
    static func image(_ url: URL, side: Int) -> NSImage? {
        guard case .success(let data) = FileBytes.mapped(url, cap: FileCap.image), let source = source(data) else { return nil }
        return image(source, side: side)
    }

    /// As a PNG, decoded whole within `maxPixels` (a pasted, dropped or saved picture).
    static func png(_ data: Data) -> Data? {
        guard let source = source(data), let pixels = pixels(source),
            let whole = decode(source, pixels: pixels, side: Int(max(pixels.width, pixels.height)))
        else { return nil }
        return NSBitmapImageRep(cgImage: whole).representation(using: .png, properties: [:])
    }

    /// An SVG drawn by the system to a bitmap at most `side` pixels on its longest side and
    /// `maxPixels` in all: its declared size can be anything (116 bytes can say 10000 × 10000).
    static func svg(_ data: Data, side: Int) -> NSBitmapImageRep? {
        guard let svg = NSImage(data: data), svg.size.width > 0, svg.size.height > 0 else { return nil }
        let scale = min(1, CGFloat(side) / max(svg.size.width, svg.size.height),
                        (CGFloat(maxPixels) / (svg.size.width * svg.size.height)).squareRoot())
        let width = max(1, Int(svg.size.width * scale)), height = max(1, Int(svg.size.height * scale))
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        svg.draw(in: NSRect(x: 0, y: 0, width: width, height: height))
        NSGraphicsContext.restoreGraphicsState()
        return rep
    }

    /// `image(_:side:)` off the main actor.
    static func decoded(_ data: Data, side: Int) async -> NSImage? {
        await Task.detached(priority: .userInitiated) { Sent(image(data, side: side)) }.value.image
    }

    private struct Sent: @unchecked Sendable {
        let image: NSImage?
        init(_ image: NSImage?) { self.image = image }
    }

    private static func image(_ source: CGImageSource, side: Int) -> NSImage? {
        guard let pixels = pixels(source), let decoded = decode(source, pixels: pixels, side: side) else { return nil }
        return NSImage(cgImage: decoded, size: pixels)
    }
}

/// An image file or image bytes, read once for its size, decoded again at the size it's shown
/// (the image tab and the viewer zoom by decoding more of it, up to `ImageDecode.maxPixels`).
final class Picture: @unchecked Sendable {
    private let source: CGImageSource
    /// One decode at a time from the one source.
    private let lock = NSLock()
    /// Its pixels, upright.
    let pixels: CGSize
    /// Points per pixel: `@2x` and `@3x` files are drawn at their scale.
    let scale: CGFloat

    /// Its size in points: 100% is one pixel per point, as in VS Code.
    var size: NSSize { NSSize(width: pixels.width / scale, height: pixels.height / scale) }

    /// A file, read as `FileBytes` reads one: up to `FileCap.image`, mapped.
    convenience init?(url: URL) {
        guard case .success(let data) = FileBytes.mapped(url, cap: FileCap.image), let source = ImageDecode.source(data) else { return nil }
        let name = url.deletingPathExtension().lastPathComponent
        self.init(source, scale: name.hasSuffix("@3x") ? 3 : name.hasSuffix("@2x") ? 2 : 1)
    }

    convenience init?(data: Data) {
        guard let source = ImageDecode.source(data) else { return nil }
        self.init(source, scale: 1)
    }

    private init?(_ source: CGImageSource, scale: CGFloat) {
        guard let pixels = ImageDecode.pixels(source) else { return nil }
        self.source = source
        self.pixels = pixels
        self.scale = scale
    }

    /// The longest side wanted for `points` of its longest side on a `backing`× screen, in
    /// steps of a power of two (so a zoom doesn't decode it again for every few percent), never
    /// past what it has or `ImageDecode.maxPixels`.
    func side(showing points: CGFloat, backing: CGFloat) -> Int {
        let wanted = max(256, Int((points * backing).rounded(.up)))
        let step = 1 << Int((log2(Double(wanted))).rounded(.up))
        return ImageDecode.side(step, of: pixels)
    }

    /// Its whole, as far as `ImageDecode.maxPixels` allows.
    var fullSide: Int { ImageDecode.side(Int(max(pixels.width, pixels.height)), of: pixels) }

    /// Decoded to `side` pixels on its longest side, drawn at its full size in points.
    func image(side: Int) -> NSImage? {
        guard let decoded = lock.withLock({ ImageDecode.decode(source, pixels: pixels, side: side) }) else { return nil }
        return NSImage(cgImage: decoded, size: size)
    }
}
