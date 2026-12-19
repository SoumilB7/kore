import AVFoundation
import AppKit
import HostClient
import ImageIO
import KoreCore
import Observation
import UniformTypeIdentifiers
import src

final class AttachmentLook {
    let preview: Thumbnail?
    let poster: Poster?

    init(preview: Thumbnail?, poster: Poster?) {
        self.preview = preview
        self.poster = poster
    }
}

extension Attachment {
    init(url: URL) {
        let kind = Attachments.kind(of: url)
        if BoxFileRef.path(url) != nil {
            self.init(name: url.lastPathComponent, kind: kind, url: url, imageData: nil, look: AttachmentLook(preview: nil, poster: nil))
            return
        }
        let preview: Thumbnail?, poster: Poster?
        if AttachedMedia.kind(of: url).video {
            preview = nil
            poster = Poster(url: url, video: true)
        } else if kind == .image, url.pathExtension.lowercased() == "svg" {
            preview = nil
            poster = Poster(url: url, video: false)
        } else {
            preview = kind == .image ? Thumbnail { (try? FileBytes.mapped(url, cap: FileCap.image).get()).flatMap(ImageDecode.source) } : nil
            poster = nil
        }
        self.init(name: url.lastPathComponent, kind: kind, url: url, imageData: nil, look: AttachmentLook(preview: preview, poster: poster))
    }

    init(name: String, kind: Kind, imageData: Data? = nil) {
        let preview = imageData.map { data in Thumbnail { ImageDecode.source(data) } }
        self.init(name: name, kind: kind, url: nil, imageData: imageData, look: AttachmentLook(preview: preview, poster: nil))
    }

    private var pictures: AttachmentLook? { look.map { unsafeDowncast($0, to: AttachmentLook.self) } }

    var poster: Poster? { pictures?.poster }

    var thumbnail: NSImage? { pictures?.preview?.image }

    func readyThumbnail() async -> NSImage? { await pictures?.preview?.ready() }

    @MainActor var showsPicture: Bool { thumbnail != nil || poster?.image != nil }

    var picture: Picture? {
        guard kind == .image else { return nil }
        return url.flatMap(Picture.init(url:)) ?? imageData.flatMap(Picture.init(data:))
    }
}

@Observable final class Thumbnail: @unchecked Sendable {
    static let maxPixels = 176

    @ObservationIgnored private let lock = NSLock()
    @ObservationIgnored private var source: (@Sendable () -> CGImageSource?)?
    @ObservationIgnored private var making: Task<NSImage?, Never>?
    private var made: NSImage?

    init(_ source: @escaping @Sendable () -> CGImageSource?) { self.source = source }

    var image: NSImage? {
        let current = made
        if current == nil { start() }
        return current
    }

    func ready() async -> NSImage? { await start().value }

    @discardableResult private func start() -> Task<NSImage?, Never> {
        lock.withLock {
            if let making { return making }
            let make = source
            source = nil
            let task = Task { [weak self] () -> NSImage? in
                let image = await FileBytes.off { LoadedImage(make?().flatMap(Thumbnail.thumbnail)) }.image
                await MainActor.run { self?.made = image }
                return image
            }
            making = task
            return task
        }
    }

    static func thumbnail(_ source: CGImageSource) -> NSImage? {
        guard let pixels = ImageDecode.pixels(source), pixels.width * pixels.height <= CGFloat(FileCap.thumbPixels),
            let image = ImageDecode.decode(source, pixels: pixels, side: maxPixels)
        else { return nil }
        return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }
}

@MainActor @Observable final class Poster {
    private(set) var image: NSImage?
    @ObservationIgnored let video: Bool
    @ObservationIgnored private let url: URL
    @ObservationIgnored private var started = false

    nonisolated init(url: URL, video: Bool) {
        self.url = url
        self.video = video
    }

    func make() {
        guard !started else { return }
        started = true
        let (url, video) = (url, video)
        Task {
            let made = await Task.detached(priority: .utility) { video ? await Self.frame(url) : Self.drawn(url) }.value
            UILog.event("poster", ["kind": video ? "video" : "svg", "made": made == nil ? "0" : "1"])
            guard let made else { return }
            image = NSImage(cgImage: made.image, size: NSSize(width: made.image.width, height: made.image.height))
        }
    }

    private struct Frame: @unchecked Sendable {
        let image: CGImage
    }

    private nonisolated static func frame(_ url: URL) async -> Frame? {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: Thumbnail.maxPixels, height: Thumbnail.maxPixels)
        guard let (image, _) = try? await generator.image(at: .zero) else { return nil }
        return Frame(image: image)
    }

    private nonisolated static func drawn(_ url: URL) -> Frame? {
        autoreleasepool {
            guard let data = FileBytes.read(url, cap: FileCap.text), let image = NSImage(data: data),
                image.size.width > 0, image.size.height > 0
            else { return nil }
            let scale = CGFloat(Thumbnail.maxPixels) / max(image.size.width, image.size.height)
            let width = max(1, Int((image.size.width * scale).rounded())), height = max(1, Int((image.size.height * scale).rounded()))
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                let context = CGContext(
                    data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
            else { return nil }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
            image.draw(in: NSRect(x: 0, y: 0, width: width, height: height))
            NSGraphicsContext.restoreGraphicsState()
            return context.makeImage().map(Frame.init)
        }
    }
}

extension Attachments {
    enum Pasted: Sendable {
        case files([URL])
        case image(Data)

        func urls() async -> [URL]? {
            switch self {
            case .files(let urls): urls
            case .image(let data): await FileBytes.off { Attachments.saveImage(data) }.map { [$0] }
            }
        }
    }

    @MainActor static func pasted(_ pasteboard: NSPasteboard) -> Pasted? {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL], !urls.isEmpty {
            return .files(urls)
        }
        guard !isText(pasteboard.string(forType: .string)), let data = imageData(pasteboard) else { return nil }
        return .image(data)
    }

    @MainActor static func fromPasteboard(_ pasteboard: NSPasteboard) async -> [URL]? {
        await pasted(pasteboard)?.urls()
    }

    static func imageData(_ pasteboard: NSPasteboard) -> Data? {
        let readable = Set(NSBitmapImageRep.imageTypes)
        guard let type = pasteboard.types?.first(where: { readable.contains($0.rawValue) }) else { return nil }
        return pasteboard.data(forType: type)
    }

    static func isText(_ string: String?) -> Bool {
        let text = (string ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return false }
        guard !text.contains(where: \.isNewline) else { return true }
        if let scheme = URL(string: text)?.scheme?.lowercased(), ["http", "https", "file", "data"].contains(scheme) {
            return false
        }
        return UTType(filenameExtension: (text as NSString).pathExtension)?.conforms(to: .image) != true
    }

    static func load(_ providers: [NSItemProvider], into deliver: @escaping @MainActor ([URL]) -> Void) {
        for provider in providers {
            if provider.canLoadObject(ofClass: URL.self) {
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url, url.isFileURL else { return }
                    Task { @MainActor in deliver(TreeDrag.expand([url])) }
                }
            } else if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                _ = provider.loadDataRepresentation(for: .image) { data, _ in
                    guard let data, let url = saveImage(data) else { return }
                    Task { @MainActor in deliver([url]) }
                }
            }
        }
    }

    static func saveImage(_ data: Data) -> URL? {
        let isPNG = data.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        guard let png = isPNG ? data : ImageDecode.png(data) else { return nil }
        let directory = pictures
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for _ in 0..<3 {
            let url = directory.appendingPathComponent("Image \(UUID().uuidString.prefix(8)).png")
            if (try? png.write(to: url, options: .withoutOverwriting)) != nil { return url }
        }
        return nil
    }

    static var pictures: URL { KoreFolders.support.appendingPathComponent("Pictures", isDirectory: true) }


    static func chips(fromClaude content: JSONValue) -> [Attachment] {
        (content.array ?? []).compactMap { block in
            switch block["type"]?.string {
            case "image":
                let data = block["source"]?["data"]?.string.flatMap { Data(base64Encoded: $0) }
                return Attachment(name: "Image", kind: .image, imageData: data)
            case "document":
                let isPDF = block["source"]?["media_type"]?.string == "application/pdf"
                return Attachment(name: block["title"]?.string ?? "Document", kind: isPDF ? .pdf : .text)
            default:
                return nil
            }
        }
    }

    static func chips(fromCodex content: JSONValue) -> [Attachment] {
        (content.array ?? []).compactMap { item in
            guard let path = item["path"]?.string else { return nil }
            switch item["type"]?.string {
            case "localImage", "mention": return Attachment(url: URL(fileURLWithPath: path))
            default: return nil
            }
        }
    }
}
