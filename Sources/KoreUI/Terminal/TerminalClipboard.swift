import AppKit
import Darwin
import SwiftTerm

@MainActor
enum TerminalClipboard {
    static var board: NSPasteboard { StoryHost.installed ? NSPasteboard(name: StoryHost.board) : .general }

    static func copy(from view: TerminalView) {
        guard let selected = view.getSelection() else { return }
        let text = trimmed(selected)
        guard !text.isEmpty else { return }
        board.clearContents()
        board.setString(text, forType: .string)
    }

    static func trimmed(_ text: String) -> String {
        var lines = text.components(separatedBy: "\n").map { line in
            String(line.reversed().drop { $0 == " " || $0 == "\t" || $0 == "\r" }.reversed())
        }
        while lines.count > 1, lines.last?.isEmpty == true { lines.removeLast() }
        return lines.joined(separator: "\n")
    }

    static func write(_ content: Data) {
        guard let text = String(data: content, encoding: .utf8) else { return }
        board.clearContents()
        board.setString(text, forType: .string)
    }
}

@MainActor
final class TerminalTypeAhead {
    private enum Held { case paste(String), keys([UInt8]) }
    private var waiting: [Held] = []
    private var watch: Task<Void, Never>?
    private var started = false
    private let ready: () -> Bool
    private let deliver: (String) -> Void
    private let send: ([UInt8]) -> Void

    init(ready: @escaping () -> Bool, deliver: @escaping (String) -> Void, send: @escaping ([UInt8]) -> Void = { _ in }) {
        self.ready = ready
        self.deliver = deliver
        self.send = send
    }

    func paste(_ text: String) {
        guard !text.isEmpty else { return }
        hold(.paste(text))
    }

    func keys(_ bytes: [UInt8]) {
        guard !started, bytes.first != 0x1B else { return send(bytes) }
        hold(.keys(bytes))
    }

    private func hold(_ item: Held) {
        if waiting.isEmpty, started || ready() {
            started = true
            return give(item)
        }
        waiting.append(item)
        guard watch == nil else { return }
        watch = Task { [weak self] in
            for _ in 0..<200 {
                try? await Task.sleep(for: .milliseconds(50))
                guard let self, !Task.isCancelled else { return }
                if self.ready() { break }
            }
            self?.flush()
        }
    }

    private func give(_ item: Held) {
        switch item {
        case .paste(let text): deliver(text)
        case .keys(let bytes): send(bytes)
        }
    }

    func flush() {
        watch?.cancel()
        watch = nil
        started = true
        let held = waiting
        waiting = []
        held.forEach(give)
    }

    func cancel() {
        watch?.cancel()
        watch = nil
        waiting = []
    }
}

// Hold a paste until the shell's line editor takes the pty out of canonical mode at its prompt.
final class KoreLocalTerminalView: LocalProcessTerminalView, KoreShellView {
    lazy var typeAhead = TerminalTypeAhead(
        ready: { [weak self] in self?.editorUp ?? true }, deliver: { [weak self] in self?.pasteText($0) },
        send: { [weak self] in self?.typed($0) })

    private func typed(_ bytes: [UInt8]) {
        process.send(data: bytes[...])
    }
    private var guardian: TerminalDelegateGuard?

    func guardClipboard() {
        let guardian = TerminalDelegateGuard(self)
        self.guardian = guardian
        terminalDelegate = guardian
    }

    var editorUp: Bool {
        guard process.running, process.childfd >= 0 else { return false }
        var settings = termios()
        return tcgetattr(process.childfd, &settings) == 0 && settings.c_lflag & tcflag_t(ICANON) == 0
    }

    override func paste(_ sender: Any) {
        typeAhead.paste(TerminalClipboard.board.string(forType: .string) ?? "")
    }

    override func copy(_ sender: Any) { TerminalClipboard.copy(from: self) }

    var editorReady: Bool { editorUp }
    private var optionClicked = false

    override func mouseDown(with event: NSEvent) {
        optionClicked = ShellKeys.optionClick(event, in: self)
        if !optionClicked { super.mouseDown(with: event) }
    }

    override func mouseUp(with event: NSEvent) {
        if optionClicked { optionClicked = false } else { super.mouseUp(with: event) }
    }
}

final class KoreBoxTerminalView: TerminalView, KoreShellView {
    var typeAhead: TerminalTypeAhead?
    var editorSays: () -> Bool = { false }
    var editorReady: Bool { editorSays() }
    private var optionClicked = false

    override func mouseDown(with event: NSEvent) {
        optionClicked = ShellKeys.optionClick(event, in: self)
        if !optionClicked { super.mouseDown(with: event) }
    }

    override func mouseUp(with event: NSEvent) {
        if optionClicked { optionClicked = false } else { super.mouseUp(with: event) }
    }

    override func paste(_ sender: Any) {
        let text = TerminalClipboard.board.string(forType: .string) ?? ""
        if let typeAhead { typeAhead.paste(text) } else { pasteText(text) }
    }

    override func copy(_ sender: Any) { TerminalClipboard.copy(from: self) }
}

@MainActor
final class TerminalDelegateGuard: TerminalViewDelegate {
    private unowned let view: LocalProcessTerminalView
    private var inner: TerminalViewDelegate { view }

    init(_ view: LocalProcessTerminalView) { self.view = view }

    func sizeChanged(source: TerminalView, newCols: Int, newRows: Int) { inner.sizeChanged(source: source, newCols: newCols, newRows: newRows) }
    func setTerminalTitle(source: TerminalView, title: String) { inner.setTerminalTitle(source: source, title: title) }
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) { inner.hostCurrentDirectoryUpdate(source: source, directory: directory) }
    func send(source: TerminalView, data: ArraySlice<UInt8>) {
        guard let local = view as? KoreLocalTerminalView else { return inner.send(source: source, data: data) }
        local.typeAhead.keys(Array(data))
    }
    func scrolled(source: TerminalView, position: Double) { inner.scrolled(source: source, position: position) }
    func requestOpenLink(source: TerminalView, link: String, params: [String: String]) { inner.requestOpenLink(source: source, link: link, params: params) }
    func bell(source: TerminalView) { inner.bell(source: source) }
    func clipboardCopy(source: TerminalView, content: Data) { TerminalClipboard.write(content) }
    func clipboardRead(source: TerminalView) -> Data? { nil }
    func kittyClipboardCapabilities(source: TerminalView) -> KittyClipboardCapabilities { [] }
    func kittyClipboardAvailableMimeTypes(source: TerminalView, location: KittyClipboardLocation) -> [String]? { nil }
    func kittyClipboardRead(source: TerminalView, location: KittyClipboardLocation, mimeType: String) -> KittyClipboardReadResult? { nil }
    func kittyClipboardWrite(source: TerminalView, location: KittyClipboardLocation, content: KittyClipboardWriteContent) -> KittyClipboardWriteResult { .unsupported }
    func kittyClipboardRequestPermission(source: TerminalView, request: KittyClipboardPermissionRequest) -> KittyClipboardPermissionResult { .deny }
    func iTermContent(source: TerminalView, content: ArraySlice<UInt8>) { inner.iTermContent(source: source, content: content) }
    func rangeChanged(source: TerminalView, startY: Int, endY: Int) { inner.rangeChanged(source: source, startY: startY, endY: endY) }
    func programStatusChanged(source: TerminalView, records: [TerminalProgramStatus]) { inner.programStatusChanged(source: source, records: records) }
}
