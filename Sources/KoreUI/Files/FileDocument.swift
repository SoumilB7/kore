import AppKit
import HostClient
import LinkProtocol
import KoreCore
import Observation

/// A file open in a tab: its text (in the editor's own storage, so switching tabs keeps the
/// text, caret, scroll and undo), whether it has unsaved edits, and how it differs from the
/// disk. Loaded when its tab first shows.
@MainActor @Observable
final class FileDocument: Identifiable {
    enum Notice: Equatable {
        case deleted
        /// Changed on disk while there are unsaved edits.
        case changed
        /// Automatic saves never open a modal alert; edits stay in the document.
        case saveFailed(String)
    }

    private(set) var url: URL
    var path: String { url.path }
    private(set) var file = TextFile(content: .missing)
    private(set) var loaded = false
    private(set) var isDirty = false
    private(set) var notice: Notice?
    /// Opened past the size limit: plain text, read-only.
    private(set) var readOnly = false
    var language: Language
    var wrap: Bool
    /// For the status row.
    var caret = Caret()

    struct Caret: Equatable {
        var line = 1
        var column = 1
        var selected = 0
    }

    /// A place in the file: a 1-based line and a UTF-16 column range in it.
    struct Place: Equatable {
        let line: Int
        let columns: Range<Int>
    }

    /// Selected once the editor shows the text (a search hit opened before the file loaded).
    @ObservationIgnored var pendingPlace: Place?

    /// Selects `place` in the editor, now if it's showing, else when it does.
    func reveal(_ place: Place) {
        pendingPlace = place
        // A match is shown in the text, not a renderer's view of it.
        showsRaw = true
        if loaded, isText { editor.applyPendingPlace() }
    }

    /// Lines the last reload from disk changed (UTF-16 ranges), for the editor's flash.
    @ObservationIgnored var reloadedRanges: [NSRange] = []
    /// Bumped when the text is replaced from disk, so the editor recolours, and on any other
    /// change on disk, so a renderer reloads (its text may never have been loaded).
    private(set) var revision = 0
    /// The disk's stamp as last seen, to tell a real change from an event that changed nothing.
    @ObservationIgnored private var diskStamp: TextFile.Stamp?
    /// The renderer for this file, and the tab's raw ⇄ rendered choice.
    let rendering = FileRendering()
    /// The tab shows the editor although a renderer matches (rendered comes first).
    var showsRaw: Bool {
        get { rendering.showsRaw }
        set { rendering.showsRaw = newValue }
    }

    @ObservationIgnored let storage = NSTextStorage()
    @ObservationIgnored private var saved = ""
    /// The source's SHA-256 as last read or written: an external edit is caught even when size and
    /// modification date match, without holding the bytes (the disk's is hashed off the main actor).
    @ObservationIgnored private var savedHash: String?
    /// The disk read in flight (`load`, `reloadInPlace`, `openAnyway`): never on the main actor.
    @ObservationIgnored private var reading: Task<Void, Never>?
    @ObservationIgnored private var readGeneration = 0
    /// Bumps with each edit: a reload read meanwhile doesn't replace them.
    @ObservationIgnored private var editsRevision = 0
    @ObservationIgnored private var savedLineEnding = TextFile.LineEnding.lf
    @ObservationIgnored private let autoSave: FileAutoSave
    @ObservationIgnored private var autoSaveTask: Task<Void, Never>?
    @ObservationIgnored private var autoSaveGeneration = 0
    @ObservationIgnored private var closed = false
    @ObservationIgnored lazy var editor = CodeEditorController(document: self)

    let id = UUID()
    var name: String { url.lastPathComponent }

    /// A file on a box (`BoxFiles`): read and saved over the link (`fs.read`, `fs.write` with the
    /// stamp it was read at, so a change on the box meanwhile is a conflict, never overwritten).
    /// `url` is its stand-in under the box window's folder, for the path row; nothing on this Mac
    /// is read or written there. Read-only past what the box sends (2 MB).
    @ObservationIgnored private(set) var box: BoxFile?
    /// A box image's picture, once read.
    private(set) var boxImage: NSImage?
    /// A box file's bytes as last read or saved, in a private temporary file, for the renderers
    /// (Markdown, HTML, images, CSV, diagrams), which read a file. Gone with the document.
    private(set) var preview: URL?
    @ObservationIgnored private let previewFolder = PreviewFolder()
    /// What renderers read: a box file's preview copy, else the file.
    var renderURL: URL { preview ?? url }
    /// The box sent only the first part of the file: its whole size.
    private(set) var boxCut: Int64?
    /// A box file whose renderer needs it on this Mac (`BoxFileCache`): its copy coming, too
    /// large for one, or why it didn't come. Nil once `preview` is the copy, or for any other file.
    private(set) var boxCopy: BoxCopyState?
    @ObservationIgnored private var copying = false
    @ObservationIgnored private var copyAgain = false

    enum BoxCopyState: Equatable {
        case loading
        case tooLarge(Int64)
        case failed(String)
    }

    struct BoxFile {
        var path: String
        let alias: String
        let read: @MainActor (String, FileStamp?) async -> Result<BoxFileRead, HostRefusal>
        let write: @MainActor (String, Data, FileStamp?) async -> Result<FileStamp, BoxWriteFailure>
        /// The file's bytes to this Mac for a renderer (`BoxFileCache.copy`); nil: never.
        var copy: (@MainActor (String) async -> Result<BoxFileCache.Copy, BoxFetchFailure>)?
        var reading = false
        var saving = false
        /// The file as last read or written: what a save checks against.
        var stamp: FileStamp?
        /// The box's own stamp when a save found it changed: Keep Mine writes over that.
        var theirs: FileStamp?
    }

    init(
        box path: String, alias: String, standIn: URL, read: @escaping @MainActor (String, FileStamp?) async -> Result<BoxFileRead, HostRefusal>,
        write: @escaping @MainActor (String, Data, FileStamp?) async -> Result<FileStamp, BoxWriteFailure>,
        copy: (@MainActor (String) async -> Result<BoxFileCache.Copy, BoxFetchFailure>)? = nil
    ) {
        autoSave = .shared
        url = standIn
        box = BoxFile(path: path, alias: alias, read: read, write: write, copy: copy)
        let language = Language.of(standIn)
        self.language = language
        wrap = Self.wraps(language)
        autoSave.register(self)
    }

    init(url: URL, autoSave: FileAutoSave = .shared) {
        self.autoSave = autoSave
        // The real path, as the watcher, the tree and other tabs see it.
        let url = URL(fileURLWithPath: realPath(url.path))
        self.url = url
        let language = Language.of(url)
        self.language = language
        wrap = Self.wraps(language)
        diskStamp = TextFile.Stamp.of(url)
        autoSave.register(self)
        rendering.handover = { [weak self] toRaw in self?.handOver(toRaw: toRaw) ?? true }
    }

    private static func wraps(_ language: Language) -> Bool {
        language.id == "markdown" || language.id == "plaintext"
    }

    // MARK: - Loading and saving

    /// The file was renamed or moved in the explorer; the text and edits stay.
    func moved(to url: URL) {
        cancelAutoSave()
        self.url = url
        // A rename changes the path, not the source the edits were based on (hashed off the main actor).
        if let savedHash {
            Task { [weak self] in
                let same = await FileBytes.off { FileBytes.sha256(url) == savedHash }
                guard let self, same, self.url == url else { return }
                self.file.stamp = TextFile.Stamp.of(url)
                self.diskStamp = self.file.stamp
            }
        }
        let language = Language.of(url)
        if language != self.language {
            self.language = language
            editor.setLanguage(language)
        }
        scheduleAutoSave()
    }

    func loadIfNeeded() {
        guard !loaded, reading == nil else { return }
        load()
    }

    /// Reads the file off the main actor (up to the edit limit; past it, its size only) and shows
    /// it when read: the tab is blank meanwhile. The task, for a caller that waits for it.
    @discardableResult func load() -> Task<Void, Never> {
        if box != nil {
            loadFromBox()
            return Task {}
        }
        cancelAutoSave()
        return read { document, file, hash, starts in
            document.loaded = true
            document.file = file
            document.savedHash = hash
            document.diskStamp = file.stamp
            document.notice = nil
            if case .text(let text) = file.content { document.setText(text, starts: starts) }
        }
    }

    /// The file, its hash and its text's line starts, worked out off the main actor, then `apply`
    /// on them unless another read started meanwhile.
    private func read(_ apply: @escaping @MainActor (FileDocument, TextFile, String?, [Int]?) -> Void) -> Task<Void, Never> {
        readGeneration &+= 1
        let generation = readGeneration
        let url = url
        let task = Task { [weak self] in
            let (file, hash, starts) = await FileBytes.off { () -> (TextFile, String?, [Int]?) in
                let (file, bytes) = TextFile.readWithBytes(url)
                guard case .text(let text) = file.content else { return (file, bytes.map(FileRestore.sha256), nil) }
                return (file, bytes.map(FileRestore.sha256), LineIndex.starts(of: text as NSString))
            }
            guard let self, self.readGeneration == generation else { return }
            self.reading = nil
            apply(self, file, hash, starts)
        }
        reading = task
        return task
    }

    /// The read in flight, for tests and storylines that wait for it.
    var pendingRead: Task<Void, Never>? { reading }

    /// The box file moved (renamed or moved in the explorer): its path there and its stand-in.
    func boxMoved(to path: String, standIn: URL) {
        guard box != nil else { return }
        box?.path = path
        url = standIn
        let language = Language.of(standIn)
        if language != self.language {
            self.language = language
            editor.setLanguage(language)
        }
    }

    /// Moved to the box's trash from the explorer: said, the edits kept (Save writes it again).
    func boxGone() {
        guard box != nil else { return }
        cancelAutoSave()
        notice = .deleted
    }

    /// The box says the file changed (its folder's watch, or a turn's end): read again. Without
    /// edits the text changes in place, the caret kept; with edits, the notice asks.
    func reloadFromBox() {
        guard box != nil, loaded, isText || boxCopied else { return }
        if copying {
            copyAgain = true
            return
        }
        loadFromBox(again: true)
    }

    /// `preview` is a copy of the whole file (`BoxFileCache`), read again when the box says it changed.
    private var boxCopied: Bool { box?.copy != nil && preview != nil && !isText }

    private func loadFromBox(again: Bool = false, discard: Bool = false) {
        guard var box, !box.reading else { return }
        box.reading = true
        self.box = box
        Task { [weak self] in
            // Read again: only what changed comes (the box says `unchanged` otherwise).
            let result = await box.read(box.path, again && !discard ? box.stamp : nil)
            guard let self else { return }
            // An image is decoded first (to a screen's width at most, off the main actor: its
            // header can say any size), so it's loaded only once it can be shown.
            var decoded: NSImage?
            if case .success(let read) = result, read.kind == .image, !read.unchanged, let data = read.image {
                decoded = await ImageDecode.decoded(data, side: ImageDecode.screenSide)
            }
            self.box?.reading = false
            self.loaded = true
            if case .success(let read) = result, read.unchanged { return }
            // A workbook, a PDF, a film: the whole file to this Mac for its renderer.
            if case .success(let read) = result, self.copyFromBox(read, again: again) { return }
            switch result {
            case .failure(let why):
                // Read again and couldn't: what's shown stays (a save says if it's gone).
                if again { return }
                self.file = TextFile(content: .unreadable(why.message))
            case .success(let read):
                switch read.kind {
                case .text:
                    let text = read.text ?? ""
                    let crlf = TextFile.lineEnding(of: text) == .crlf
                    let normal = text.replacingOccurrences(of: "\r\n", with: "\n")
                    if again, !discard {
                        guard read.stamp != self.box?.stamp else { return }
                        if isDirty {
                            self.box?.theirs = read.stamp
                            notice = .changed
                            return
                        }
                    }
                    self.box?.stamp = read.stamp
                    self.box?.theirs = nil
                    self.boxCut = read.truncated ? read.size : nil
                    // Past what the box sends, or a box that can't say when it was read: no saving.
                    self.readOnly = read.truncated || read.stamp == nil
                    if notice == .deleted || discard { notice = nil }
                    self.keepPreview(Data(text.utf8))
                    if again, isText {
                        self.replaceInPlace(normal, lineEnding: crlf ? .crlf : .lf)
                    } else {
                        self.file = TextFile(content: .text(normal), lineEnding: crlf ? .crlf : .lf, indent: TextFile.detectIndent(normal))
                        self.setText(normal)
                    }
                case .image:
                    if let data = read.image, let image = decoded {
                        self.keepPreview(data)
                        self.boxImage = image
                        self.file = TextFile(content: .image)
                    } else {
                        self.file = TextFile(content: .tooLarge(Int(read.size)))
                    }
                case .binary, .unknown:
                    self.file = TextFile(content: .binary)
                }
            }
        }
    }

    /// A box file a renderer needs on this Mac (`BoxFileCache.wants`) that the read didn't bring
    /// whole (binary, an image past what the box sends, cut text): its copy comes, "Loading…"
    /// until it does; a copy shown stays until the new one is in. False: not such a file.
    private func copyFromBox(_ read: BoxFileRead, again: Bool) -> Bool {
        guard let box, let copy = box.copy, BoxFileCache.wants(name) else { return false }
        switch read.kind {
        case .binary, .unknown: break
        case .image: if read.image != nil { return false }
        // Bytes that came as text: whole, and not a binary file read as best it could be (a PDF
        // with no NUL near its start).
        case .text: if !read.truncated, !(read.text ?? "").contains("\u{FFFD}") { return false }
        }
        if again, let stamp = read.stamp, stamp == box.stamp, preview != nil { return true }
        copying = true
        if preview == nil { boxCopy = .loading }
        file = TextFile(content: .binary)
        boxImage = nil
        boxCut = nil
        readOnly = true
        let path = box.path
        Task { [weak self] in
            let result = await copy(path)
            guard let self else { return }
            copying = false
            switch result {
            case .success(let copied):
                self.box?.stamp = copied.stamp ?? read.stamp
                boxCopy = nil
                if preview != copied.url { preview = copied.url }
                // Changed on the box: the renderer reads the new bytes where the old ones were.
                if copied.fresh, again { revision += 1 }
            case .failure(.tooLarge(let size)):
                preview = nil
                boxCopy = .tooLarge(size)
            case .failure(.refused(let why)):
                if preview == nil { boxCopy = .failed(why) }
            }
            if copyAgain {
                copyAgain = false
                reloadFromBox()
            }
        }
        return true
    }

    /// A box file too large to preview here, to this Mac's Downloads: the explorer's copy, its
    /// progress and its word when done.
    func downloadFromBox() {
        guard let box else { return }
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true)
        FilePaste.carry([.box(alias: box.alias, path: box.path)], into: .mac(downloads.path), move: false) { _ in }
    }

    /// The bytes the renderers read, in this document's own temporary folder.
    private func keepPreview(_ data: Data) {
        guard let folder = previewFolder.url else { return }
        let file = folder.appendingPathComponent(url.lastPathComponent)
        do {
            try data.write(to: file, options: .atomic)
            // A box's bytes, marked as come from elsewhere (`BoxLanding`).
            BoxLanding.quarantine(file.path)
            if preview != file { preview = file }
        } catch {}
    }

    /// Text that came again, replacing only what differs (the caret and scroll stay).
    private func replaceInPlace(_ text: String, lineEnding: TextFile.LineEnding) {
        cancelAutoSave()
        file.content = .text(text)
        file.lineEnding = lineEnding
        savedLineEnding = lineEnding
        let old = storage.string as NSString
        let new = text as NSString
        let prefix = Self.commonPrefix(old, new)
        let suffix = Self.commonSuffix(old, new, limit: min(old.length, new.length) - prefix)
        let replaced = NSRange(location: prefix, length: old.length - prefix - suffix)
        let inserted = new.substring(with: NSRange(location: prefix, length: new.length - prefix - suffix))
        saved = text
        if replaced.length > 0 || !inserted.isEmpty {
            reloadedRanges = [NSRange(location: prefix, length: (inserted as NSString).length)]
            editor.replaceFromDisk(replaced, with: inserted)
        }
        isDirty = false
        revision += 1
    }

    /// Saves to the box: the text as the file had it (line endings, encoding, BOM), checked
    /// against the stamp it was read at. A change there meanwhile is a conflict (the notice:
    /// Compare, Reload, Keep Mine); a file gone since is said as deleted (Save writes it again).
    private func saveToBox(automatically: Bool) {
        guard var box, !box.saving, isText, !readOnly else { return }
        let text = storage.string
        let out = file.lineEnding == .crlf ? text.replacingOccurrences(of: "\n", with: "\r\n") : text
        guard var data = out.data(using: file.encoding) else { return }
        if file.hasBOM, file.encoding == .utf8 { data.insert(contentsOf: [0xEF, 0xBB, 0xBF], at: 0) }
        // Keep Mine writes over theirs; a file deleted there is written new.
        let base = notice == .deleted ? nil : box.theirs ?? box.stamp
        box.saving = true
        self.box = box
        Task { [weak self] in
            let result = await box.write(box.path, data, base)
            guard let self else { return }
            self.box?.saving = false
            switch result {
            case .success(let stamp):
                self.box?.stamp = stamp
                self.box?.theirs = nil
                saved = text
                savedLineEnding = file.lineEnding
                isDirty = storage.string != text
                notice = nil
                editor.refreshChanges()
                // A renderer showing this file shows what was saved.
                keepPreview(data)
                revision += 1
                if isDirty { scheduleAutoSave() }
            case .failure(.conflict(let theirs)):
                if let theirs {
                    self.box?.theirs = theirs
                    notice = .changed
                } else {
                    notice = .deleted
                }
            case .failure(.refused(let why)):
                notice = .saveFailed(why)
            }
        }
    }

    /// Opens a file over the size limit as plain, read-only text: up to `FileCap.readOnlyText` of
    /// its start (no further than `showable` lays out at once), read off the main actor; a longer
    /// file shows its start, and says so.
    @discardableResult func openAnyway() -> Task<Void, Never> {
        let url = url
        return Task { [weak self] in
            if let pending = self?.reading { await pending.value }
            guard let self, self.box == nil, case .tooLarge(let size) = self.file.content else { return }
            let head = await FileBytes.off { () -> (Int, String, [Int])? in
                guard let shown = FileBytes.head(url, FileCap.readOnlyText).map(FileDocument.showable) else { return nil }
                let text = String(decoding: shown, as: UTF8.self)
                return (shown.count, text, LineIndex.starts(of: text as NSString))
            }
            guard let (shown, text, starts) = head, case .tooLarge = self.file.content, self.url == url else { return }
            self.mainStep {
                self.readOnly = true
                self.language = .plain
                self.wrap = false
                self.shownStart = size > shown ? shown : nil
                self.file.content = .text(text)
                self.setText(text, starts: starts)
            }
        }
    }

    /// Runs Open Anyway's main-thread step (its text set in the editor's storage): as it is, or
    /// measured (tests: this thread's own CPU time across it, whatever else the process runs).
    @ObservationIgnored var mainStep: @MainActor (() -> Void) -> Void = { $0() }

    /// Bytes of the file's start shown read-only by Open Anyway when it's longer than that; nil
    /// when the whole file shows.
    private(set) var shownStart: Int?

    /// The longest line Open Anyway shows: the file isn't shown past it.
    nonisolated static let showableLine = 10_000

    /// The part of `head` the text view lays out at once: up to its first NUL (binary from
    /// there: a model's weights after a text header) and through at most `showableLine` bytes of
    /// any one line (one unwrapped 16 MB line held the main thread 12 s laying it out), never
    /// ending inside a character. Blocking: run it off the main actor.
    nonisolated static func showable(_ head: Data) -> Data {
        let end: Int = head.withUnsafeBytes { raw in
            let bytes = raw.bindMemory(to: UInt8.self)
            var lineStart = 0
            for i in 0..<bytes.count {
                switch bytes[i] {
                case 0: return i
                case 0x0A: lineStart = i + 1
                default:
                    guard i - lineStart < showableLine else {
                        var cut = i
                        while cut > lineStart, bytes[cut] & 0xC0 == 0x80 { cut -= 1 }
                        return cut
                    }
                }
            }
            return bytes.count
        }
        return end == head.count ? head : head.prefix(end)
    }

    /// All the text replaced; `starts`: its lines, worked out off the main actor with it.
    private func setText(_ text: String, starts: [Int]? = nil) {
        saved = text
        savedLineEnding = file.lineEnding
        let editor = editor
        editor.replacingAll = true
        storage.beginEditing()
        storage.replaceCharacters(in: NSRange(location: 0, length: storage.length), with: text)
        storage.endEditing()
        editor.replacingAll = false
        isDirty = false
        revision += 1
        editor.textReplaced(starts: starts)
    }

    var isText: Bool {
        if case .text = file.content { return true }
        return false
    }

    @discardableResult
    func save() -> Bool {
        cancelAutoSave()
        return write(automatically: false)
    }

    private func write(automatically: Bool) -> Bool {
        if let notebook = activeNotebook { return writeNotebook(notebook, automatically: automatically) }
        guard isText, !readOnly else { return false }
        if box != nil {
            saveToBox(automatically: automatically)
            return true
        }
        let text = storage.string
        let written: Data
        do {
            written = try file.encoded(text)
            // In place for a file with other hard links, atomic otherwise (`FileSave`).
            try FileSave.write(written, to: url)
            file.stamp = TextFile.Stamp.of(url)
        } catch {
            if automatically { autoSaveFailed(error.localizedDescription) }
            else {
                let window = NSApp.keyWindow
                let message = error.localizedDescription
                Task { @MainActor in await KoreAsk.tell("“\(self.name)” couldn't be saved.", detail: message, key: "save-failed", in: window) }
            }
            return false
        }
        saved = text
        savedLineEnding = file.lineEnding
        savedHash = FileRestore.sha256(written)
        diskStamp = file.stamp
        isDirty = false
        notice = nil
        editor.refreshChanges()
        if automatically { UILog.event("file-auto-save", ["id": id.uuidString, "result": "saved"]) }
        return true
    }

    /// Called by the editor after each edit.
    func edited() {
        editsRevision &+= 1
        // Retry a failed automatic save only after another edit, never on an idle timer.
        if case .saveFailed = notice { notice = nil }
        // Back to the saved text by undo is clean again; format changes remain unsaved.
        let dirty = file.lineEnding != savedLineEnding || storage.length != (saved as NSString).length || storage.string != saved
        if dirty != isDirty { isDirty = dirty }
        scheduleAutoSave()
    }

    // MARK: - Automatic saving

    func autoSaveChanged() { scheduleAutoSave() }

    private func cancelAutoSave() {
        autoSaveGeneration &+= 1
        autoSaveTask?.cancel()
        autoSaveTask = nil
    }

    private func scheduleAutoSave() {
        cancelAutoSave()
        guard autoSave.isEnabled, !closed, canSave, isDirty, notice == nil else { return }
        let generation = autoSaveGeneration
        let delay = autoSave.delay
        let pause = autoSave.pause
        let url = url
        let local = box == nil
        autoSaveTask = Task { [weak self] in
            do { try await pause(delay) } catch { return }
            // The disk's bytes against the last read or write: hashed off the main actor.
            let disk = local ? await FileBytes.off { FileBytes.sha256(url) } : nil
            guard let self, !Task.isCancelled, self.autoSaveGeneration == generation, self.url == url else { return }
            self.autoSaveTask = nil
            self.saveAutomatically(disk: disk, hashed: local)
        }
    }

    /// Before a close prompt, finish a safe pending save. Conflicts/errors stay dirty so the
    /// existing Save/Discard/Cancel question can decide what happens to those edits. Checks the
    /// disk by size and modification date only: no read on the main actor.
    @discardableResult func flushAutoSave() -> Bool {
        cancelAutoSave()
        return !isDirty || saveAutomatically(disk: nil, hashed: false)
    }

    /// A confirmed close/discard must not leave a delayed write behind.
    func closeAutoSave() {
        closed = true
        cancelAutoSave()
        notebook?.notebookClosed()
    }

    /// A reopened tab can keep its document, undo, and caret without keeping a stale task.
    func resumeAutoSave() {
        closed = false
        scheduleAutoSave()
    }

    private func autoSaveFailed(_ reason: String) {
        notice = .saveFailed(reason)
        UILog.event("file-auto-save", ["id": id.uuidString, "result": "failed"])
    }

    /// `disk`: the file's hash now, read off the main actor when `hashed` (else the stamp alone
    /// decides).
    @discardableResult private func saveAutomatically(disk: String?, hashed: Bool) -> Bool {
        guard autoSave.isEnabled, !closed, canSave, isDirty, notice == nil else { return false }
        if box != nil {
            saveToBox(automatically: true)
            return true
        }
        guard let stamp = TextFile.Stamp.of(url) else {
            if FileManager.default.fileExists(atPath: path) { autoSaveFailed("Kore can't read this file.") }
            else {
                notice = .deleted
                UILog.event("file-auto-save", ["id": id.uuidString, "result": "deleted"])
            }
            return false
        }
        guard stamp == file.stamp else {
            notice = .changed
            UILog.event("file-auto-save", ["id": id.uuidString, "result": "changed"])
            return false
        }
        guard FileManager.default.isWritableFile(atPath: path) else {
            autoSaveFailed("This file is read-only. Your edits aren't saved.")
            return false
        }
        guard let savedHash, !hashed || disk != nil else {
            autoSaveFailed("Kore can't read this file. Your edits aren't saved.")
            return false
        }
        guard !hashed || disk == savedHash else {
            notice = .changed
            UILog.event("file-auto-save", ["id": id.uuidString, "result": "changed"])
            return false
        }
        return write(automatically: true)
    }

    // MARK: - Notebooks

    /// An editable notebook's Preview (`NotebookEditor`), attached while its tab shows it: the dot
    /// follows its edits and a save writes its bytes. While the tab shows Source, the text is the
    /// truth as for any file (`notebookToText` / `textToNotebook` hand over at the switch).
    @ObservationIgnored private(set) weak var notebook: (any NotebookSaving)?

    /// The notebook is the tab's truth now.
    var activeNotebook: (any NotebookSaving)? { showsRaw || box != nil || readOnly ? nil : notebook }

    /// What a save needs: editor text, or the notebook.
    private var canSave: Bool { activeNotebook != nil || (loaded && isText && !readOnly) }

    /// The notebook read `bytes` from the disk: what a later auto-save compares the disk with.
    func attachNotebook(_ notebook: any NotebookSaving, read bytes: Data) {
        attachNotebook(notebook, hash: FileRestore.sha256(bytes))
    }

    /// The same, by the disk's hash (`FileBytes.sha256`, read off the main actor).
    func attachNotebook(_ notebook: any NotebookSaving, hash: String?) {
        self.notebook = notebook
        savedHash = hash
        file.stamp = TextFile.Stamp.of(url)
        diskStamp = file.stamp
        if !notebook.notebookDirty, isDirty, !loaded || storage.string == saved { isDirty = false }
    }

    /// The notebook changed (an edit, a run, an output).
    func notebookEdited() {
        guard let notebook = activeNotebook else { return }
        if case .saveFailed = notice { notice = nil }
        let dirty = notebook.notebookDirty
        if dirty != isDirty { isDirty = dirty }
        scheduleAutoSave()
    }

    /// The Preview | Source switch: the notebook's state goes to the text, or back.
    private func handOver(toRaw: Bool) -> Bool {
        guard notebook != nil else { return true }
        if toRaw {
            notebookToText()
            return true
        }
        guard textToNotebook() else {
            rendering.failure = .init(reason: "This text isn't a notebook Kore can read. Showing the source.", line: nil)
            return false
        }
        return true
    }

    /// Preview → Source: the notebook's unsaved state becomes the editor's text.
    func notebookToText() {
        guard let notebook, box == nil, !readOnly, notebook.notebookDirty else { return }
        // The text is read off the main actor first; the hand-over follows once it's there.
        if !loaded {
            let pending = reading ?? load()
            Task { [weak self] in
                await pending.value
                if self?.loaded == true { self?.notebookToText() }
            }
            return
        }
        guard isText else { return }
        let text = String(decoding: notebook.notebookData, as: UTF8.self)
        guard text != storage.string else { return }
        storage.beginEditing()
        storage.replaceCharacters(in: NSRange(location: 0, length: storage.length), with: text)
        storage.endEditing()
        editor.textReplaced()
        edited()
    }

    /// Source → Preview: edited text goes back to the notebook. False when it isn't a notebook
    /// any more (the tab stays on Source with the reason).
    func textToNotebook() -> Bool {
        guard let notebook, loaded, isText, box == nil else { return true }
        let data = Data(storage.string.utf8)
        guard data != notebook.notebookData else { return true }
        guard notebook.notebookReplaced(by: data, dirty: isDirty) else { return false }
        return true
    }

    private func writeNotebook(_ notebook: any NotebookSaving, automatically: Bool) -> Bool {
        let data = notebook.notebookData
        do {
            try FileSave.write(data, to: url)
        } catch {
            if automatically { autoSaveFailed(error.localizedDescription) }
            else {
                let window = NSApp.keyWindow
                let message = error.localizedDescription
                Task { @MainActor in await KoreAsk.tell("“\(self.name)” couldn't be saved.", detail: message, key: "save-failed", in: window) }
            }
            return false
        }
        savedHash = FileRestore.sha256(data)
        file.stamp = TextFile.Stamp.of(url)
        diskStamp = file.stamp
        // The editor's text, if read, is stale now: read again at the next Source.
        if loaded, box == nil {
            loaded = false
            file = TextFile(content: .missing, stamp: file.stamp)
        }
        isDirty = false
        notice = nil
        notebook.notebookSaved()
        if automatically { UILog.event("file-auto-save", ["id": id.uuidString, "result": "saved"]) }
        return true
    }

    private func notebookDiskChanged() {
        let stamp = TextFile.Stamp.of(url)
        guard stamp != diskStamp else { return }
        diskStamp = stamp
        guard let stamp else {
            if !FileManager.default.fileExists(atPath: path) { notice = .deleted }
            cancelAutoSave()
            return
        }
        if notice == .deleted { notice = nil }
        guard stamp != file.stamp else { return }
        if isDirty {
            notice = .changed
            cancelAutoSave()
            return
        }
        // Unedited: the notebook reads the new version.
        revision += 1
    }

    // MARK: - The disk

    /// Something under this path changed on disk: reload in place when there are no unsaved
    /// edits, else say so. Our own saves don't count.
    func diskChanged() {
        if activeNotebook != nil { return notebookDiskChanged() }
        let stamp = TextFile.Stamp.of(url)
        if stamp != diskStamp {
            diskStamp = stamp
            // Editor text reloading in place bumps it itself.
            if !loaded || !isText || readOnly { revision += 1 }
        }
        guard loaded else { return }
        guard let stamp else {
            if !FileManager.default.fileExists(atPath: path) { notice = .deleted }
            cancelAutoSave()
            return
        }
        if notice == .deleted { notice = nil }
        guard stamp != file.stamp else { return }
        guard isText, !readOnly else {
            load()
            return
        }
        if isDirty {
            notice = .changed
            cancelAutoSave()
            return
        }
        reloadInPlace()
    }

    /// Replaces only what changed, so the caret and scroll stay, and remembers the changed
    /// lines for the flash. The disk is read off the main actor; edits made meanwhile aren't
    /// replaced (the tab says the disk changed instead).
    @discardableResult func reloadInPlace() -> Task<Void, Never> {
        if box != nil {
            loadFromBox(again: true, discard: true)
            return Task {}
        }
        if activeNotebook != nil {
            // The notebook reads the disk again (its `reloadToken`).
            isDirty = false
            notice = nil
            revision += 1
            return Task {}
        }
        cancelAutoSave()
        let edits = editsRevision
        return read { document, next, hash, _ in document.reloaded(next, hash: hash, edits: edits) }
    }

    private func reloaded(_ next: TextFile, hash: String?, edits: Int) {
        guard edits == editsRevision else {
            notice = .changed
            return
        }
        savedHash = hash
        guard case .text(let text) = next.content else {
            file = next
            return
        }
        file = next
        diskStamp = next.stamp
        savedLineEnding = next.lineEnding
        let old = storage.string as NSString
        let new = text as NSString
        let prefix = Self.commonPrefix(old, new)
        let suffix = Self.commonSuffix(old, new, limit: min(old.length, new.length) - prefix)
        let replaced = NSRange(location: prefix, length: old.length - prefix - suffix)
        let inserted = new.substring(with: NSRange(location: prefix, length: new.length - prefix - suffix))
        saved = text
        if replaced.length > 0 || !inserted.isEmpty {
            reloadedRanges = [NSRange(location: prefix, length: (inserted as NSString).length)]
            editor.replaceFromDisk(replaced, with: inserted)
        }
        isDirty = false
        notice = nil
        revision += 1
    }

    /// The disk against the unsaved edits, for the changes modal.
    func compare() async -> FileChange? {
        if let box {
            guard case .success(let read) = await box.read(box.path, nil), let theirs = read.text else { return nil }
            return await UnifiedDiff.compare(old: theirs.replacingOccurrences(of: "\r\n", with: "\n"), new: storage.string, path: path)
        }
        let url = url
        guard case .text(let disk) = await FileBytes.off({ TextFile.read(url).content }) else { return nil }
        let mine = activeNotebook.map { String(decoding: $0.notebookData, as: UTF8.self) } ?? storage.string
        return await UnifiedDiff.compare(old: disk, new: mine, path: path)
    }

    /// Keeps the edits; the next save overwrites the disk.
    func keepMine() {
        if box != nil {
            notice = nil
            return saveToBox(automatically: false)
        }
        file.stamp = TextFile.Stamp.of(url)
        diskStamp = file.stamp
        notice = nil
        // What's there now is what the next save may overwrite: hashed off the main actor.
        let url = url
        Task { [weak self] in
            let hash = await FileBytes.off { FileBytes.sha256(url) }
            guard let self, self.url == url else { return }
            self.savedHash = hash
            self.scheduleAutoSave()
        }
    }

    private static func commonPrefix(_ a: NSString, _ b: NSString) -> Int {
        let n = min(a.length, b.length)
        var i = 0
        while i < n, a.character(at: i) == b.character(at: i) { i += 1 }
        return i
    }

    private static func commonSuffix(_ a: NSString, _ b: NSString, limit: Int) -> Int {
        var i = 0
        while i < limit, a.character(at: a.length - 1 - i) == b.character(at: b.length - 1 - i) { i += 1 }
        return i
    }

    // MARK: - Status

    var indent: TextFile.Indent { file.indent }

    func setIndent(_ indent: TextFile.Indent) { file.indent = indent }

    /// VS Code's "Convert Indentation": every line's leading whitespace rewritten as tabs or as
    /// spaces of the current width (4 when the file uses tabs), keeping each line's column. One
    /// edit, so one undo; nothing else on a line changes.
    func convertIndentation(toTabs: Bool) {
        guard isText, !readOnly else { return }
        let width = if case .spaces(let n) = file.indent { n } else { 4 }
        let old = storage.string as NSString
        let new = Self.reindent(storage.string, width: width, toTabs: toTabs) as NSString
        file.indent = toTabs ? .tabs : .spaces(width)
        guard !old.isEqual(to: new as String) else { return }
        let prefix = Self.commonPrefix(old, new)
        let suffix = Self.commonSuffix(old, new, limit: min(old.length, new.length) - prefix)
        let range = NSRange(location: prefix, length: old.length - prefix - suffix)
        let inserted = new.substring(with: NSRange(location: prefix, length: new.length - prefix - suffix))
        let text = editor.textView
        guard text.shouldChangeText(in: range, replacementString: inserted) else { return }
        text.textStorage?.replaceCharacters(in: range, with: inserted)
        text.didChangeText()
    }

    /// Leading tabs and spaces as columns (a tab to the next multiple of `width`), then written
    /// back as tabs (and spaces for a remainder) or as spaces. Lines are what NSString counts as
    /// lines (`\n`, `\r\n`, a lone `\r`, U+2028), each kept with its own ending; a last line
    /// with no ending stays without one.
    static func reindent(_ text: String, width: Int, toTabs: Bool) -> String {
        let string = text as NSString
        var out = ""
        out.reserveCapacity(text.utf8.count)
        var start = 0
        while start < string.length {
            var lineEnd = 0
            var contentsEnd = 0
            string.getLineStart(nil, end: &lineEnd, contentsEnd: &contentsEnd, for: NSRange(location: start, length: 0))
            var column = 0
            var indentEnd = start
            while indentEnd < contentsEnd {
                let c = string.character(at: indentEnd)
                guard c == 0x20 || c == 0x09 else { break }
                column = c == 0x09 ? (column / width + 1) * width : column + 1
                indentEnd += 1
            }
            // A blank line, or one with no indentation, keeps what it had.
            if indentEnd == contentsEnd || column == 0 {
                out += string.substring(with: NSRange(location: start, length: lineEnd - start))
            } else {
                out += toTabs
                    ? String(repeating: "\t", count: column / width) + String(repeating: " ", count: column % width)
                    : String(repeating: " ", count: column)
                out += string.substring(with: NSRange(location: indentEnd, length: lineEnd - indentEnd))
            }
            start = lineEnd
        }
        return out
    }

    var lineEnding: TextFile.LineEnding { file.lineEnding }

    func setLineEnding(_ ending: TextFile.LineEnding) {
        guard ending != file.lineEnding else { return }
        file.lineEnding = ending
        if case .saveFailed = notice { notice = nil }
        isDirty = ending != savedLineEnding || storage.string != saved
        scheduleAutoSave()
    }

    var encodingName: String {
        switch file.encoding {
        case .utf8: file.hasBOM ? "UTF-8 with BOM" : "UTF-8"
        case .utf16: "UTF-16"
        case .isoLatin1: "Western (ISO 8859-1)"
        default: "Unknown"
        }
    }
}

/// A box document's private temporary folder (0700) for its preview copy: made on first use,
/// removed with the document.
final class PreviewFolder: @unchecked Sendable {
    private var made: URL?

    var url: URL? {
        if let made { return made }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("kore-box-previews/" + UUID().uuidString, isDirectory: true)
        guard (try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])) != nil
        else { return nil }
        made = folder
        return folder
    }

    deinit { if let made { try? FileManager.default.removeItem(at: made) } }
}
