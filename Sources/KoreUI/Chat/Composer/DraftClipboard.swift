import AppKit
import KoreCore
import src
import UniformTypeIdentifiers

/// A whole composer draft on a pasteboard (⌘A ⌘C): its text, its command and its attachments,
/// in their order, so ⌘V in another chat's composer puts it back as it was.
///
/// The board holds one item with Kore's own type and the text, then one item per attachment
/// with its file URL, and an image's own bytes under the image's type, so another app pastes
/// the text, the files or the pictures. The text comes first, where an app reading only text
/// looks; in Kore the chips sit above the text whatever the order.
struct DraftClipboard: Codable, Equatable, Sendable {
    struct File: Codable, Equatable, Sendable {
        let path: String
        let name: String
        /// An image's file as it is on disk, byte for byte (its EXIF orientation with it): put
        /// back when the file has gone (a pasted image's temp file, cleaned up).
        let image: Data?
    }

    /// Whose draft it was: a command goes back to the chip only where it means the same.
    let provider: String
    let text: String
    let command: ChatDraft.Command?
    let files: [File]

    static let type = NSPasteboard.PasteboardType("dev.kore.composer-draft")
    /// An image bigger than this travels by its path alone.
    static let maxImageBytes = 32_000_000

    /// The clipboard; a storyline's own board in storylines, so the owner's is never touched.
    @MainActor static var pasteboard: NSPasteboard {
        StoryHost.installed ? NSPasteboard(name: StoryHost.board) : .general
    }

    init(provider: String, text: String, command: ChatDraft.Command?, files: [File]) {
        self.provider = provider
        self.text = text
        self.command = command
        self.files = files
    }

    /// The draft's files by their paths; no file is read (`reading(pictures:)` adds the bytes).
    init(provider: String, text: String, command: SlashCommand?, attachments: [Attachment]) {
        let files = attachments.compactMap { attachment in
            attachment.url.map { File(path: $0.path, name: attachment.name, image: nil) }
        }
        self.init(provider: provider, text: text, command: command.map(ChatDraft.Command.init), files: files)
    }

    /// The paths of the attachments that are pictures.
    static func pictures(_ attachments: [Attachment]) -> Set<String> {
        Set(attachments.filter { $0.kind == .image }.compactMap { $0.url?.path })
    }

    /// The same draft with each picture's bytes (`pictures`: their paths), read from its file
    /// when it's at most `maxImageBytes`. Blocking: call it off the main actor.
    func reading(pictures: Set<String>) -> DraftClipboard {
        DraftClipboard(
            provider: provider, text: text, command: command,
            files: files.map { file in
                guard file.image == nil, pictures.contains(file.path) else { return file }
                return File(path: file.path, name: file.name, image: FileBytes.read(URL(fileURLWithPath: file.path), cap: Self.maxImageBytes))
            })
    }

    /// ⌘C of a whole draft: on `board` at once, its files by their paths, so ⌘V right after
    /// pastes it; its pictures' bytes are read off the main actor and join it a moment later,
    /// unless the board has changed meanwhile. The task: done once they have.
    @MainActor @discardableResult
    static func copy(provider: String, text: String, command: SlashCommand?, attachments: [Attachment], to board: NSPasteboard) -> Task<Void, Never>? {
        let draft = DraftClipboard(provider: provider, text: text, command: command, attachments: attachments)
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

    /// The draft as one text, the command first, as it would be sent.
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
        let items = [draft] + files.map { file in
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

    /// A draft's bytes on `board`, nil when there's none: the board read, nothing decoded.
    @MainActor static func data(on board: NSPasteboard) -> Data? {
        guard board.availableType(from: [type]) != nil else { return nil }
        return board.pasteboardItems?.lazy.compactMap({ $0.data(forType: type) }).first
    }

    /// The draft in `data` (its pictures' bytes with it, up to 32 MB each).
    static func decode(_ data: Data) -> DraftClipboard? {
        try? PropertyListDecoder().decode(DraftClipboard.self, from: data)
    }

    /// The draft on `board`, decoded where it's asked (the tests).
    @MainActor static func read(from board: NSPasteboard) -> DraftClipboard? {
        data(on: board).flatMap(decode)
    }

    /// ⌘V of a whole draft: the board read on the main actor, the draft decoded and its files
    /// placed (`urls`) on Kore's I/O queue. Nil when the board holds no draft.
    @MainActor static func pasting(from board: NSPasteboard) -> Task<(DraftClipboard, [URL])?, Never>? {
        guard let data = data(on: board) else { return nil }
        return Task { await FileBytes.off { decode(data).map { ($0, $0.urls()) } } }
    }

    static func isOn(_ board: NSPasteboard) -> Bool { board.availableType(from: [type]) != nil }

    /// The files to attach, in their order: each where it is, as Finder's copy would give it;
    /// an image whose file has gone, its bytes in a new file of the same name. Blocking: call
    /// it off the main actor (`pasting`).
    func urls() -> [URL] {
        files.compactMap { file in
            var folder: ObjCBool = false
            // A folder keeps its trailing slash: its chip shows it as a folder.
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
