import AppKit
import ImageIO
import KoreCore

enum ImageDecode {
    static let maxPixels = 50_000_000

    static func source(_ data: Data) -> CGImageSource? {
        CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary)
    }

    static func pixels(_ source: CGImageSource) -> CGSize? {
        guard CGImageSourceGetCount(source) > 0,
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
            let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int,
            width > 0, height > 0
        else { return nil }
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        return orientation >= 5 && orientation <= 8 ? CGSize(width: height, height: width) : CGSize(width: width, height: height)
    }

    static func side(_ side: Int, of pixels: CGSize) -> Int {
        let long = max(pixels.width, pixels.height)
        let fit = min(1, CGFloat(side) / long, (CGFloat(maxPixels) / (pixels.width * pixels.height)).squareRoot())
        return max(1, Int((long * fit).rounded(.down)))
    }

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

    @MainActor static var screenSide: Int {
        let sides = NSScreen.screens.map { max($0.frame.width, $0.frame.height) * $0.backingScaleFactor }
        return Int(sides.max() ?? 3840)
    }

    static func image(_ data: Data, side: Int) -> NSImage? {
        guard let source = source(data) else { return nil }
        return image(source, side: side)
    }

    static func image(_ url: URL, side: Int) -> NSImage? {
        guard case .success(let data) = FileBytes.mapped(url, cap: FileCap.image), let source = source(data) else { return nil }
        return image(source, side: side)
    }

    static func png(_ data: Data) -> Data? {
        guard let source = source(data), let pixels = pixels(source),
            let whole = decode(source, pixels: pixels, side: Int(max(pixels.width, pixels.height)))
        else { return nil }
        return NSBitmapImageRep(cgImage: whole).representation(using: .png, properties: [:])
    }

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

final class Picture: @unchecked Sendable {
    private let source: CGImageSource
    private let lock = NSLock()
    let pixels: CGSize
    let scale: CGFloat

    var size: NSSize { NSSize(width: pixels.width / scale, height: pixels.height / scale) }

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

    func side(showing points: CGFloat, backing: CGFloat) -> Int {
        let wanted = max(256, Int((points * backing).rounded(.up)))
        let step = 1 << Int((log2(Double(wanted))).rounded(.up))
        return ImageDecode.side(step, of: pixels)
    }

    var fullSide: Int { ImageDecode.side(Int(max(pixels.width, pixels.height)), of: pixels) }

    func image(side: Int) -> NSImage? {
        guard let decoded = lock.withLock({ ImageDecode.decode(source, pixels: pixels, side: side) }) else { return nil }
        return NSImage(cgImage: decoded, size: size)
    }
}
