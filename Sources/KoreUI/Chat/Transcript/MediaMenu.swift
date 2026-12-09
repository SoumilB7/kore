import AppKit
import ImageIO
import KoreCore
import src
import UniformTypeIdentifiers

@MainActor
enum MediaMenu {
    struct Target {
        var name: String
        var url: URL?
        var data: Data?

        init(name: String? = nil, url: URL?, data: Data? = nil) {
            self.name = name ?? url?.lastPathComponent ?? "Image"
            self.url = url
            self.data = data
        }

        init(_ attachment: Attachment) {
            let gone = attachment.url.map { !FileManager.default.fileExists(atPath: $0.path) } ?? true
            self.init(name: attachment.name, url: attachment.url, data: attachment.kind == .image && gone ? attachment.imageData : nil)
        }

        var isImage: Bool { data != nil || url.map { Attachments.kind(of: $0) == .image } == true }
        var isVideo: Bool { url.map { AttachedMedia.kind(of: $0).video } == true }
        var file: URL? { url.flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil } }
    }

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
            items.append(OptionItem("Copy Image", enabled: file != nil || target.data != nil,
                                    action: act("copy-image") { Task { await copyImage(target, to: TranscriptSelection.pasteboard) } }))
        } else {
            items.append(OptionItem("Copy File", enabled: file != nil,
                                    action: act("copy-file") { if let file { copyFile(file, to: TranscriptSelection.pasteboard) } }))
        }
        items.append(OptionItem("Copy Path", enabled: target.url != nil,
                                action: act("copy-path") { if let url = target.url { copyPath(url, to: TranscriptSelection.pasteboard) } }))
        if image || video {
            items.append(OptionItem("Save As…", enabled: file != nil || target.data != nil, action: act("save") { saveAs(target) }))
        }
        items.append(.rule)
        items.append(OptionItem("Open", enabled: openInKore != nil, action: act("kore") { openInKore?() }))
        items.append(OptionItem(SafeOpen.defaultAppTitle(file), enabled: file != nil, action: act("open") { if let file { open(file) } }))
        items.append(OptionItem("Reveal in Finder", enabled: file != nil, action: act("reveal") { if let file { reveal(file) } }))
        return items
    }

    static func items(link url: URL, folder: URL?, openLink: @escaping (URL) -> Void) -> [OptionItem]? {
        guard case .file(let file, _) = ChatLink(url, folder: folder) else { return nil }
        return items(Target(url: file)) { openLink(file) }
    }

    @discardableResult
    static func copyImage(_ target: Target, to board: NSPasteboard) async -> Bool {
        let types: [(NSPasteboard.PasteboardType, Data)]
        if let file = target.file {
            let made = await FileBytes.off { CopiedPicture.of(file) }
            guard let made else { return false }
            types = made.types
        } else {
            guard let data = target.data else { return false }
            let made = await FileBytes.off { CopiedPicture.of(data, type: nil) }
            guard let made else { return false }
            types = made.types
        }
        let item = NSPasteboardItem()
        for (type, data) in types where item.data(forType: type) == nil { item.setData(data, forType: type) }
        board.clearContents()
        return board.writeObjects([item])
    }

    private struct CopiedPicture: Sendable {
        let types: [(NSPasteboard.PasteboardType, Data)]

        static let svgSide = 2048

        static func of(_ file: URL) -> CopiedPicture? {
            guard let bytes = FileBytes.read(file, cap: FileCap.image) else { return nil }
            return of(bytes, type: UTType(filenameExtension: file.pathExtension))
        }

        static func of(_ bytes: Data, type declared: UTType?) -> CopiedPicture? {
            let source = ImageDecode.source(bytes)
            let type = declared.flatMap { $0.conforms(to: .image) ? $0 : nil }
                ?? source.flatMap(CGImageSourceGetType).flatMap { UTType($0 as String) }
            var types: [(NSPasteboard.PasteboardType, Data)] = type.map { [(NSPasteboard.PasteboardType($0.identifier), bytes)] } ?? []
            var tiff: Data?
            if type?.conforms(to: .svg) == true {
                tiff = ImageDecode.svg(bytes, side: svgSide)?.tiffRepresentation
            } else if let source, let pixels = ImageDecode.pixels(source), pixels.width * pixels.height <= CGFloat(ImageDecode.maxPixels),
                let whole = ImageDecode.decode(source, pixels: pixels, side: Int(max(pixels.width, pixels.height)))
            {
                tiff = NSBitmapImageRep(cgImage: whole).tiffRepresentation
            }
            if let tiff {
                types.append((.tiff, tiff))
                if let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) { types.append((.png, png)) }
            }
            return types.isEmpty ? nil : CopiedPicture(types: types)
        }
    }

    @discardableResult
    static func copyFile(_ url: URL, to board: NSPasteboard) -> Bool {
        board.clearContents()
        return board.writeObjects([url as NSURL])
    }

    static func copyPath(_ url: URL, to board: NSPasteboard) {
        board.clearContents()
        board.setString(url.path, forType: .string)
    }

    private static func open(_ url: URL) {
        SafeOpen.openWithDefaultApp(url, in: nil) { url in
            if StoryHost.installed { TranscriptSelection.opened.append(url) } else { NSWorkspace.shared.open(url) }
        }
    }

    private static func reveal(_ url: URL) { StoryHost.reveal([url]) }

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
            } else if let data = target.data {
                if data.starts(with: [0x89, 0x50, 0x4E, 0x47]) {
                    try data.write(to: destination, options: .atomic)
                } else if let png = ImageDecode.png(data) {
                    try png.write(to: destination, options: .atomic)
                }
            }
        } catch {
            UILog.event("media-save-failed", ["kind": target.isVideo ? "video" : "image"])
        }
    }
}
