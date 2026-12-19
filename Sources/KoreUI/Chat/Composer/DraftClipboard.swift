import AppKit
import HostClient
import KoreCore
import src
import UniformTypeIdentifiers

struct DraftClipboard: Codable, Equatable, Sendable {
    struct File: Codable, Equatable, Sendable {
        let path: String
        let name: String
        let image: Data?
        var box: String? = nil
    }

    let provider: String
    let text: String
    let command: ChatDraft.Command?
    let files: [File]

    static let type = NSPasteboard.PasteboardType("dev.kore.composer-draft")
    static let maxImageBytes = 32_000_000

    @MainActor static var pasteboard: NSPasteboard {
        StoryHost.installed ? NSPasteboard(name: StoryHost.board) : .general
    }

    init(provider: String, text: String, command: ChatDraft.Command?, files: [File]) {
        self.provider = provider
        self.text = text
        self.command = command
        self.files = files
    }

    init(provider: String, text: String, command: SlashCommand?, attachments: [Attachment], box: String? = nil) {
        let files = attachments.compactMap { attachment in
            attachment.url.map { url in
                BoxFileRef.path(url).map { File(path: $0, name: attachment.name, image: nil, box: box ?? "") }
                    ?? File(path: url.path, name: attachment.name, image: nil)
            }
        }
        self.init(provider: provider, text: text, command: command.map(ChatDraft.Command.init), files: files)
    }

    static func pictures(_ attachments: [Attachment]) -> Set<String> {
        Set(attachments.filter { $0.kind == .image }.compactMap { $0.url?.path })
    }

    func reading(pictures: Set<String>) -> DraftClipboard {
        DraftClipboard(
            provider: provider, text: text, command: command,
            files: files.map { file in
                guard file.image == nil, file.box == nil, pictures.contains(file.path) else { return file }
                return File(path: file.path, name: file.name, image: FileBytes.read(URL(fileURLWithPath: file.path), cap: Self.maxImageBytes))
            })
    }

    @MainActor @discardableResult
    static func copy(provider: String, text: String, command: SlashCommand?, attachments: [Attachment], box: String? = nil, to board: NSPasteboard) -> Task<Void, Never>? {
        let draft = DraftClipboard(provider: provider, text: text, command: command, attachments: attachments, box: box)
        draft.write(to: board)
        let pictures = Self.pictures(attachments)
        guard !pictures.isEmpty else { return nil }
        let written = board.changeCount
        return Task { @MainActor in
            let whole = await FileBytes.off { draft.reading(pictures: pictures) }
            guard board.changeCount == written, whole != draft else { return }
            whole.write(to: board)
        }
    }

    var plainText: String {
        guard let command, command.kind == .command else { return text }
        return text.isEmpty ? "/\(command.name)" : "/\(command.name) \(text)"
    }

    func write(to board: NSPasteboard) {
        guard let data = try? PropertyListEncoder.binary.encode(self) else { return }
        let draft = NSPasteboardItem()
        draft.setData(data, forType: Self.type)
        let plain = plainText
        if !plain.isEmpty { draft.setString(plain, forType: .string) }
        let items = [draft] + files.filter { $0.box == nil }.map { file in
            let item = NSPasteboardItem()
            item.setString(URL(fileURLWithPath: file.path).absoluteString, forType: .fileURL)
            if let image = file.image, let type = UTType(filenameExtension: (file.name as NSString).pathExtension) {
                item.setData(image, forType: NSPasteboard.PasteboardType(type.identifier))
            }
            return item
        }
        board.clearContents()
        board.writeObjects(items)
    }

    @MainActor static func data(on board: NSPasteboard) -> Data? {
        guard board.availableType(from: [type]) != nil else { return nil }
        return board.pasteboardItems?.lazy.compactMap({ $0.data(forType: type) }).first
    }

    static func decode(_ data: Data) -> DraftClipboard? {
        try? PropertyListDecoder().decode(DraftClipboard.self, from: data)
    }

    @MainActor static func read(from board: NSPasteboard) -> DraftClipboard? {
        data(on: board).flatMap(decode)
    }

    @MainActor static func pasting(from board: NSPasteboard, box: String? = nil) -> Task<(DraftClipboard, [URL])?, Never>? {
        guard let data = data(on: board) else { return nil }
        return Task { await FileBytes.off { decode(data).map { ($0, $0.urls(box: box)) } } }
    }

    static func isOn(_ board: NSPasteboard) -> Bool { board.availableType(from: [type]) != nil }

    func urls(box: String? = nil) -> [URL] {
        files.compactMap { file in
            if let from = file.box { return from == box ? BoxFileRef.url(file.path) : nil }
            var folder: ObjCBool = false
            if FileManager.default.fileExists(atPath: file.path, isDirectory: &folder) {
                return URL(fileURLWithPath: file.path, isDirectory: folder.boolValue)
            }
            let url = URL(fileURLWithPath: file.path)
            guard let image = file.image else { return nil }
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("Kore", isDirectory: true)
                .appendingPathComponent(String(UUID().uuidString.prefix(8)), isDirectory: true)
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let copy = directory.appendingPathComponent(file.name.isEmpty ? url.lastPathComponent : file.name)
            return (try? image.write(to: copy)) != nil ? copy : nil
        }
    }
}

extension PropertyListEncoder {
    fileprivate static var binary: PropertyListEncoder {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        return encoder
    }
}
