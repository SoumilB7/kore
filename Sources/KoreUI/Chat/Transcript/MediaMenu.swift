import AppKit
import ImageIO
import KoreCore
import src
import UniformTypeIdentifiers

/// The right-click menu of an image or a file in a chat (a message's chip, a tool's file, a
/// link to one, the viewer's SVG or video), in Kore's own popup: copy it or its path, save a
/// picture or a video, open it in Kore or in its app, show it in Finder. "Open" is Kore's, as in the explorer. Copies go where the transcript's do (`TranscriptSelection.pasteboard`).
@MainActor
enum MediaMenu {
    struct Target {
        var name: String
        /// A picture known only from history: the one it was sent as.
        var url: URL?
        var image: NSImage?

        init(name: String? = nil, url: URL?, image: NSImage? = nil) {
            self.name = name ?? url?.lastPathComponent ?? "Image"
            self.url = url
            self.image = image
        }

        /// The picture itself only when its file is gone (one known from history): a file is read
        /// when it's copied, off the main actor, never when the menu is made.
        init(_ attachment: Attachment) {
            let gone = attachment.url.map { !FileManager.default.fileExists(atPath: $0.path) } ?? true
            self.init(name: attachment.name, url: attachment.url, image: attachment.kind == .image && gone ? attachment.image : nil)
        }

        var isImage: Bool { image != nil || url.map { Attachments.kind(of: $0) == .image } == true }
        var isVideo: Bool { url.map { AttachedMedia.kind(of: $0).video } == true }
        /// Its file, when it's still there.
        var file: URL? { url.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil } }
    }

    /// `openInKore`: a Kore tab for it (or the image viewer, for a picture with no file).
    static func items(_ target: Target, openInKore: (() -> Void)?) -> [OptionItem] {
        let file = target.file
        let image = target.isImage
        let video = !image && target.isVideo
        let kind = image ? "image" : video ? "video" : "file"
        func act(_ name: String, _ body: @escaping () -> Void) -> () -> Void {
            { UILog.event("media-menu", ["kind": kind, "action": name]); body() }
        }
        var items: [OptionItem] = []
        if image {
            items.append(OptionItem("Copy Image", enabled: file != nil || target.image != nil,
                                    action: act("copy-image") { Task { await copyImage(target, to: TranscriptSelection.pasteboard) } }))
        } else {
            items.append(OptionItem("Copy File", enabled: file != nil,
                                    action: act("copy-file") { if let file { copyFile(file, to: TranscriptSelection.pasteboard) } }))
        }
        items.append(OptionItem("Copy Path", enabled: target.url != nil,
                                action: act("copy-path") { if let url = target.url { copyPath(url, to: TranscriptSelection.pasteboard) } }))
        if image || video {
            items.append(OptionItem("Save As…", enabled: file != nil || target.image != nil, action: act("save") { saveAs(target) }))
        }
        items.append(.rule)
        items.append(OptionItem("Open", enabled: openInKore != nil, action: act("kore") { openInKore?() }))
        items.append(OptionItem(SafeOpen.defaultAppTitle(file), enabled: file != nil, action: act("open") { if let file { open(file) } }))
        items.append(OptionItem("Reveal in Finder", enabled: file != nil, action: act("reveal") { if let file { reveal(file) } }))
        return items
    }

    /// A link that names a file that's there (`ChatLink`): its menu; nil for anything else.
    static func items(link url: URL, folder: URL?, openLink: @escaping (URL) -> Void) -> [OptionItem]? {
        guard case .file(let file, _) = ChatLink(url, folder: folder) else { return nil }
        return items(Target(url: file)) { openLink(file) }
    }

    // MARK: Actions

    /// The picture as the file holds it (when it's an image type) plus TIFF and PNG, as Preview
    /// copies one; false when there's no picture to read. A file is read and decoded on Kore's I/O
    /// queue, up to `FileCap.image`; a picture past `FileCap.thumbPixels` goes as its own bytes
    /// only (decoding it is the cost).
    @discardableResult
    static func copyImage(_ target: Target, to board: NSPasteboard) async -> Bool {
        let types: [(NSPasteboard.PasteboardType, Data)]
        if let file = target.file {
            let made = await FileBytes.off { CopiedPicture.of(file) }
            guard let made else { return false }
            types = made.types
        } else {
            guard let image = target.image, let tiff = image.tiffRepresentation else { return false }
            let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:])
            types = [(.tiff, tiff)] + (png.map { [(.png, $0)] } ?? [])
        }
        let item = NSPasteboardItem()
        for (type, data) in types where item.data(forType: type) == nil { item.setData(data, forType: type) }
        board.clearContents()
        return board.writeObjects([item])
    }

    /// A picture file's pasteboard data, made off the main actor.
    private struct CopiedPicture: Sendable {
        let types: [(NSPasteboard.PasteboardType, Data)]

        static func of(_ file: URL) -> CopiedPicture? {
            guard let bytes = FileBytes.read(file, cap: FileCap.image) else { return nil }
            var types: [(NSPasteboard.PasteboardType, Data)] = []
            if let type = UTType(filenameExtension: file.pathExtension), type.conforms(to: .image) {
                types.append((NSPasteboard.PasteboardType(type.identifier), bytes))
            }
            let source = CGImageSourceCreateWithData(bytes as CFData, nil)
            let properties = source.flatMap { CGImageSourceCopyPropertiesAtIndex($0, 0, nil) as? [CFString: Any] }
            let pixels = (properties?[kCGImagePropertyPixelWidth] as? Int ?? 0) * (properties?[kCGImagePropertyPixelHeight] as? Int ?? 0)
            guard pixels <= FileCap.thumbPixels else { return types.isEmpty ? nil : CopiedPicture(types: types) }
            guard let image = NSImage(data: bytes), let tiff = image.tiffRepresentation else { return types.isEmpty ? nil : CopiedPicture(types: types) }
            types.append((.tiff, tiff))
            if let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) { types.append((.png, png)) }
            return CopiedPicture(types: types)
        }
    }

    /// A file URL, so Finder (and any app taking files) pastes the file itself.
    @discardableResult
    static func copyFile(_ url: URL, to board: NSPasteboard) -> Bool {
        board.clearContents()
        return board.writeObjects([url as NSURL])
    }

    static func copyPath(_ url: URL, to board: NSPasteboard) {
        board.clearContents()
        board.setString(url.path, forType: .string)
    }

    /// Asked first when it would run (`SafeOpen.openWithDefaultApp`). Under storylines the system
    /// gets nothing: the link is noted, as a clicked one is.
    private static func open(_ url: URL) {
        SafeOpen.openWithDefaultApp(url, in: nil) { url in
            if StoryHost.installed { TranscriptSelection.opened.append(url) } else { NSWorkspace.shared.open(url) }
        }
    }

    /// Under storylines it's recorded (`StoryHost.revealed`), as Finder isn't asked.
    private static func reveal(_ url: URL) { StoryHost.reveal([url]) }

    /// Under storylines no panel shows: the host's pick (`StoryHost.pickedSave`) is where it saves.
    private static func saveAs(_ target: Target) {
        let name = target.name.contains(".") ? target.name : target.name + ".png"
        if StoryHost.installed {
            StoryHost.picks.append("Save")
            if let destination = StoryHost.pickedSave { save(target, to: destination) }
            return
        }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = name
        let write: (NSApplication.ModalResponse) -> Void = { response in
            guard response == .OK, let destination = panel.url else { return }
            save(target, to: destination)
        }
        if let window = NSApp.keyWindow { panel.beginSheetModal(for: window, completionHandler: write) } else { panel.begin(completionHandler: write) }
    }

    private static func save(_ target: Target, to destination: URL) {
        do {
            if let file = target.file {
                if FileManager.default.fileExists(atPath: destination.path) { try FileManager.default.removeItem(at: destination) }
                try FileManager.default.copyItem(at: file, to: destination)
            } else if let tiff = target.image?.tiffRepresentation,
                      let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
                try png.write(to: destination, options: .atomic)
            }
        } catch {
            UILog.event("media-save-failed", ["kind": target.isVideo ? "video" : "image"])
        }
    }
}
