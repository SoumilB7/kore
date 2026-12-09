import Foundation
#if canImport(ImageIO)
import ImageIO
import UniformTypeIdentifiers
#endif

// Claude takes images at most 2000 px a side and 5 MB once base64-encoded.
public enum ImageFit {
    public static let maxBytes = 3_750_000
    public static let maxSide = 2000
    static let maxImages = 20
    static let supported = ["image/png", "image/jpeg", "image/gif", "image/webp"]

    #if canImport(ImageIO)
    public static func fit(_ data: Data, mediaType: String?) -> (mediaType: String, data: Data)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
            let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        else { return nil }
        let width = properties[kCGImagePropertyPixelWidth] as? Int ?? 0
        let height = properties[kCGImagePropertyPixelHeight] as? Int ?? 0
        if let mediaType, supported.contains(mediaType), data.count <= maxBytes, max(width, height) <= maxSide {
            return (mediaType, data)
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: min(maxSide, max(width, height, 1)),
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return nil }
        if let png = encode(image, .png, [:]), png.count <= maxBytes { return ("image/png", png) }
        guard let jpeg = encode(image, .jpeg, [kCGImageDestinationLossyCompressionQuality: 0.85]) else { return nil }
        return ("image/jpeg", jpeg)
    }

    public static func thumbnail(_ image: HandoffImage, side: Int = 240) -> HandoffImage? {
        guard let data = Data(base64Encoded: image.data), let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: side,
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
            let jpeg = encode(thumbnail, .jpeg, [kCGImageDestinationLossyCompressionQuality: 0.7])
        else { return nil }
        return HandoffImage(mediaType: "image/jpeg", data: jpeg.base64EncodedString())
    }

    #else
    public static func fit(_ data: Data, mediaType: String?) -> (mediaType: String, data: Data)? {
        guard let mediaType, supported.contains(mediaType), data.count <= maxBytes else { return nil }
        return (mediaType, data)
    }

    public static func thumbnail(_ image: HandoffImage, side: Int = 240) -> HandoffImage? { nil }

    #endif

    public static func fit(_ image: HandoffImage) -> HandoffImage? {
        guard let data = Data(base64Encoded: image.data), let fitted = fit(data, mediaType: image.mediaType) else { return nil }
        return fitted.data == data ? image : HandoffImage(mediaType: fitted.mediaType, data: fitted.data.base64EncodedString())
    }

    #if canImport(ImageIO)
    private static func encode(_ image: CGImage, _ type: UTType, _ properties: [CFString: Any]) -> Data? {
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out, type.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        return CGImageDestinationFinalize(destination) ? out as Data : nil
    }
    #endif
}
