import AppKit
import HostClient
import LinkProtocol
import KoreCore
import Observation

@MainActor @Observable
final class FileDocument: Identifiable {
    enum Notice: Equatable {
        case deleted
        case changed
        case saveFailed(String)
    }

    private(set) var url: URL
    var path: String { url.path }
    private(set) var file = TextFile(content: .missing)
    private(set) var loaded = false
    private(set) var isDirty = false
    private(set) var notice: Notice?
    private(set) var readOnly = false
    var frozen = false
    var language: Language
    var wrap: Bool
    var caret = Caret()

    struct Caret: Equatable {
        var line = 1
        var column = 1
        var selected = 0
    }

    struct Place: Equatable {
        let line: Int
        let columns: Range<Int>
    }

    @ObservationIgnored var pendingPlace: Place?

    func reveal(_ place: Place) {
        pendingPlace = place
        showsRaw = true
        if loaded, isText { editor.applyPendingPlace() }
    }

    @ObservationIgnored var reloadedRanges: [NSRange] = []
    private(set) var revision = 0
    @ObservationIgnored private(set) var notebookDiscards = 0
    @ObservationIgnored private var diskStamp: TextFile.Stamp?
    let rendering = FileRendering()
    var showsRaw: Bool {
        get { rendering.showsRaw }
        set { rendering.showsRaw = newValue }
    }

    @ObservationIgnored let storage = NSTextStorage()
    @ObservationIgnored private var saved = ""
    @ObservationIgnored private var savedHash: String?
    @ObservationIgnored private var reading: Task<Void, Never>?
    @ObservationIgnored private var readGeneration = 0
    @ObservationIgnored private var editsRevision = 0
    @ObservationIgnored private var savedLineEnding = TextFile.LineEnding.lf
    @ObservationIgnored private let autoSave: FileAutoSave
    @ObservationIgnored private var autoSaveTask: Task<Void, Never>?
    @ObservationIgnored private var autoSaveGeneration = 0
    @ObservationIgnored private var closed = false
    @ObservationIgnored lazy var editor = CodeEditorController(document: self)

    let id = UUID()
    var name: String { url.lastPathComponent }

    @ObservationIgnored private(set) var box: BoxFile?
    private(set) var boxImage: NSImage?
    private(set) var preview: URL?
    @ObservationIgnored private let previewFolder = PreviewFolder()
    var renderURL: URL { preview ?? url }
    private(set) var boxCut: Int64?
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
        var copy: (@MainActor (String) async -> Result<BoxFileCache.Copy, BoxFetchFailure>)?
        var reading = false
        var saving = false
        var again = false
        var stamp: FileStamp?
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

    func moved(to url: URL) {
        cancelAutoSave()
        self.url = url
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

    var pendingRead: Task<Void, Never>? { reading }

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

    func boxGone() {
        guard box != nil else { return }
        cancelAutoSave()
        notice = .deleted
    }

    func reloadFromBox() {
        guard box != nil, loaded, isText || boxCopied else { return }
        if copying {
            copyAgain = true
            return
        }
        loadFromBox(again: true)
    }

    private var boxCopied: Bool { box?.copy != nil && preview != nil && !isText }

    private func loadFromBox(again: Bool = false, discard: Bool = false) {
        guard var box, !box.reading else { return }
        box.reading = true
        self.box = box
        Task { [weak self] in
            let result = await box.read(box.path, again && !discard ? box.stamp : nil)
            guard let self else { return }
            var decoded: NSImage?
            if case .success(let read) = result, read.kind == .image, !read.unchanged, let data = read.image {
                decoded = await ImageDecode.decoded(data, side: ImageDecode.screenSide)
            }
            self.box?.reading = false
            self.loaded = true
            if case .success(let read) = result, read.unchanged { return }
            if case .success(let read) = result, self.copyFromBox(read, again: again) { return }
            switch result {
            case .failure(let why):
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

    private func copyFromBox(_ read: BoxFileRead, again: Bool) -> Bool {
        guard let box, let copy = box.copy, BoxFileCache.wants(name) else { return false }
        switch read.kind {
        case .binary, .unknown: break
        case .image: if read.image != nil { return false }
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

    func downloadFromBox(window: String) {
        guard let box else { return }
        let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Downloads", isDirectory: true)
        FilePaste.carry([.box(alias: box.alias, path: box.path)], into: .mac(downloads.path), move: false, window: window) { _ in }
    }

    private func keepPreview(_ data: Data) {
        guard let folder = previewFolder.url else { return }
        let file = folder.appendingPathComponent(url.lastPathComponent)
        do {
            try data.write(to: file, options: .atomic)
            BoxLanding.quarantine(file.path)
            if preview != file { preview = file }
        } catch {}
    }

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

    @discardableResult
    private func saveToBox(automatically: Bool) -> Bool {
        guard var box, isText, !readOnly else { return false }
        guard !box.saving else {
            self.box?.again = true
            return true
        }
        let text = storage.string
        let data: Data
        do {
            data = try file.encoded(text)
        } catch {
            if automatically { autoSaveFailed(error.localizedDescription) } else { tellSaveFailed(error.localizedDescription) }
            return false
        }
        let base = notice == .deleted ? nil : box.theirs ?? box.stamp
        box.saving = true
        box.again = false
        self.box = box
        Task { [self] in
            let result = await box.write(box.path, data, base)
            self.box?.saving = false
            let again = self.box?.again == true
            self.box?.again = false
            switch result {
            case .success(let stamp):
                self.box?.stamp = stamp
                self.box?.theirs = nil
                saved = text
                savedLineEnding = file.lineEnding
                isDirty = storage.string != text
                notice = nil
                editor.refreshChanges()
                keepPreview(data)
                revision += 1
                if isDirty, closed || again { saveToBox(automatically: false) } else if isDirty { scheduleAutoSave() }
            case .failure(.conflict(let theirs)):
                if let theirs {
                    self.box?.theirs = theirs
                    notice = .changed
                } else {
                    notice = .deleted
                }
                if closed { tellSaveFailed(theirs == nil ? "This file was deleted on \(NodeNames.name(box.alias))." : "This file changed on \(NodeNames.name(box.alias)).") }
            case .failure(.refused(let why)):
                notice = .saveFailed(why)
                if closed { tellSaveFailed(why) }
            }
        }
        return true
    }

    private func tellSaveFailed(_ message: String) {
        let window = NSApp.keyWindow
        Task { @MainActor in await KoreAsk.tell("“\(self.name)” couldn't be saved.", detail: message, key: "save-failed", in: window) }
    }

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

    @ObservationIgnored var mainStep: @MainActor (() -> Void) -> Void = { $0() }

    private(set) var shownStart: Int?

    nonisolated static let showableLine = 10_000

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
        guard isText, !readOnly, notice != .changed else { return false }
        if box != nil { return saveToBox(automatically: automatically) }
        let text = storage.string
        let written: Data
        do {
            written = try file.encoded(text)
            try FileSave.write(written, to: url)
            file.stamp = TextFile.Stamp.of(url)
        } catch {
            if automatically { autoSaveFailed(error.localizedDescription) } else { tellSaveFailed(error.localizedDescription) }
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

    func edited() {
        editsRevision &+= 1
        if case .saveFailed = notice { notice = nil }
        let dirty = file.lineEnding != savedLineEnding || storage.length != (saved as NSString).length || storage.string != saved
        if dirty != isDirty { isDirty = dirty }
        scheduleAutoSave()
    }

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
            let disk = local ? await FileBytes.off { FileBytes.sha256(url) } : nil
            guard let self, !Task.isCancelled, self.autoSaveGeneration == generation, self.url == url else { return }
            self.autoSaveTask = nil
            self.saveAutomatically(disk: disk, hashed: local)
        }
    }

    @discardableResult func flushAutoSave() -> Bool {
        cancelAutoSave()
        return !isDirty || saveAutomatically(disk: nil, hashed: false)
    }

    func closeAutoSave() {
        closed = true
        cancelAutoSave()
        notebook?.notebookClosed()
    }

    func resumeAutoSave() {
        closed = false
        scheduleAutoSave()
    }

    private func autoSaveFailed(_ reason: String) {
        notice = .saveFailed(reason)
        UILog.event("file-auto-save", ["id": id.uuidString, "result": "failed"])
    }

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

    @ObservationIgnored private(set) weak var notebook: (any NotebookSaving)?

    var activeNotebook: (any NotebookSaving)? { showsRaw || box != nil || readOnly ? nil : notebook }

    private var canSave: Bool { activeNotebook != nil || (loaded && isText && !readOnly) }

    func attachNotebook(_ notebook: any NotebookSaving, read bytes: Data) {
        attachNotebook(notebook, hash: FileRestore.sha256(bytes))
    }

    func attachNotebook(_ notebook: any NotebookSaving, hash: String?) {
        self.notebook = notebook
        savedHash = hash
        file.stamp = TextFile.Stamp.of(url)
        diskStamp = file.stamp
        if !notebook.notebookDirty, isDirty, !loaded || storage.string == saved { isDirty = false }
    }

    func notebookEdited() {
        guard let notebook = activeNotebook else { return }
        if case .saveFailed = notice { notice = nil }
        let dirty = notebook.notebookDirty
        if dirty != isDirty { isDirty = dirty }
        scheduleAutoSave()
    }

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

    func notebookToText() {
        guard let notebook, box == nil, !readOnly, notebook.notebookDirty else { return }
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

    func textToNotebook() -> Bool {
        guard let notebook, loaded, isText, box == nil else { return true }
        let data = Data(storage.string.utf8)
        guard data != notebook.notebookData else { return true }
        guard notebook.notebookReplaced(by: data, dirty: isDirty) else { return false }
        return true
    }

    private func writeNotebook(_ notebook: any NotebookSaving, automatically: Bool) -> Bool {
        if !automatically, changedSinceRead() {
            notice = .changed
            return false
        }
        let data = notebook.notebookData
        do {
            try FileSave.write(data, to: url)
        } catch {
            if automatically { autoSaveFailed(error.localizedDescription) } else { tellSaveFailed(error.localizedDescription) }
            return false
        }
        savedHash = FileRestore.sha256(data)
        file.stamp = TextFile.Stamp.of(url)
        diskStamp = file.stamp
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

    private func changedSinceRead() -> Bool {
        guard let stamp = TextFile.Stamp.of(url) else { return false }
        if stamp != file.stamp { return true }
        guard let savedHash else { return false }
        return FileBytes.sha256(url) != savedHash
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
        revision += 1
    }

    func diskChanged() {
        if activeNotebook != nil { return notebookDiskChanged() }
        let stamp = TextFile.Stamp.of(url)
        if stamp != diskStamp {
            diskStamp = stamp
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

    @discardableResult func reloadInPlace() -> Task<Void, Never> {
        if box != nil {
            loadFromBox(again: true, discard: true)
            return Task {}
        }
        if activeNotebook != nil {
            cancelAutoSave()
            notebookDiscards += 1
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

    func keepMine() {
        if box != nil {
            notice = nil
            saveToBox(automatically: false)
            return
        }
        file.stamp = TextFile.Stamp.of(url)
        diskStamp = file.stamp
        savedHash = nil
        notice = nil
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

    var indent: TextFile.Indent { file.indent }

    func setIndent(_ indent: TextFile.Indent) { file.indent = indent }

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
