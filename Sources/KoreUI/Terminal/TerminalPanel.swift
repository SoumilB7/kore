import AppKit
import KoreCore
import Observation
import src
import SwiftUI
import SwiftTerm

@MainActor @Observable
final class TerminalEntry: Identifiable {
    let id: UUID
    @ObservationIgnored let session: (any TerminalSession)?
    var shell: TerminalShell? { session as? TerminalShell }
    @ObservationIgnored weak var chat: Chat?
    private(set) var customTitle: String?
    private(set) var original: ActiveCommand?
    @ObservationIgnored let output: TerminalView?
    private(set) var outputAvailable = true
    private(set) var truncated = false
    private(set) var waiting = false
    @ObservationIgnored private var lastText: String?
    @ObservationIgnored private var follower = OutputFollower(maxBytes: Layout.Terminal.historyBytes)
    @ObservationIgnored private var followed = false
    @ObservationIgnored private var statusShown = false
    @ObservationIgnored private var endsInLine = true
    @ObservationIgnored private(set) var resets = 0

    init(shell: any TerminalSession) {
        id = shell.id
        session = shell
        original = nil
        output = nil
    }

    init(command: ActiveCommand, chat: Chat) {
        id = UUID()
        session = nil
        self.chat = chat
        original = command
        let view = TerminalView(frame: CGRect(x: 0, y: 0, width: 760, height: 220),
                                font: TerminalShell.font,
                                options: TerminalOptions(cursorStyle: .steadyBar, scrollback: Layout.Terminal.historyLines))
        output = view
        TerminalShell.style(view)
    }

    var command: ActiveCommand? {
        guard var original else { return nil }
        if let chat { return chat.commands.command(original.id) ?? original }
        if original.isLive { original.state = .ended }
        return original
    }

    func detach() {
        guard var command else { return }
        if command.isLive { command.state = .ended; command.endedAt = .now }
        original = command
        chat = nil
    }
    var title: String { customTitle ?? session?.title ?? command?.title ?? "Command" }

    func rename(_ name: String) {
        let clean = name.components(separatedBy: .controlCharacters).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        customTitle = clean.isEmpty ? nil : clean
        UILog.event("terminal-rename", ["id": id.uuidString, "custom": "\(customTitle != nil)"])
    }
    var view: TerminalView { session?.terminalView ?? output! }

    func refreshOutput() async {
        guard let chat, let command else { outputAvailable = false; return }
        if let (next, step) = await chat.followCommand(command.id, follower) {
            guard !Task.isCancelled else { return }
            follow(next, step, chat.commands.command(command.id) ?? command)
            return
        }
        guard !Task.isCancelled else { return }
        let tail = await chat.commandTail(command.id, lines: Layout.Terminal.tailLines)
        guard !Task.isCancelled else { return }
        settle(available: tail != nil, waiting: false,
               truncated: tail.map { $0.truncated || $0.lines.count >= Layout.Terminal.tailLines } ?? false)
        let text = TerminalHistory.text(chat.commands.command(command.id) ?? command, tail: OutputTail(lines: tail?.lines ?? []))
        guard text != lastText else { return }
        lastText = text
        followed = false
        output?.resetToInitialState()
        resets += 1
        output?.feed(text: text)
    }

    private func follow(_ next: OutputFollower, _ step: OutputFollower.Step, _ command: ActiveCommand) {
        follower = next
        lastText = nil
        switch step {
        case .reset(let text, let cut):
            output?.resetToInitialState()
            resets += 1
            statusShown = false
            endsInLine = true
            feed(TerminalHistory.head(command) + (cut ? TerminalHistory.cut : "") + text)
        case .append(let text):
            if !followed { output?.resetToInitialState(); resets += 1; endsInLine = true; feed(TerminalHistory.head(command)) }
            feed(text)
        case .none:
            if !followed { output?.resetToInitialState(); resets += 1; endsInLine = true; feed(TerminalHistory.head(command)) }
        }
        followed = true
        settle(available: true, waiting: command.isLive && next.empty, truncated: false)
        if !statusShown, let status = TerminalHistory.statusLine(command) {
            feed((endsInLine ? "" : "\r\n") + status)
            statusShown = true
        }
    }

    private func settle(available: Bool, waiting: Bool, truncated: Bool) {
        if outputAvailable != available { outputAvailable = available }
        if self.waiting != waiting { self.waiting = waiting }
        if self.truncated != truncated { self.truncated = truncated }
    }

    private func feed(_ text: String) {
        guard !text.isEmpty else { return }
        output?.feed(text: text)
        endsInLine = text.hasSuffix("\n")
    }
}

@MainActor @Observable
final class TerminalPanel {
    var folder: URL
    private(set) var entries: [TerminalEntry] = []
    private(set) var selected: UUID?
    private(set) var isOpen = false
    private(set) var renaming: UUID?
    var nameDraft = ""
    var height = Layout.Terminal.height
    var maximized = false
    var windowVisible = true
    @ObservationIgnored var suspendsRenderingWhenNotVisible = true
    @ObservationIgnored weak var window: NSWindow?
    @ObservationIgnored private weak var returnResponder: NSResponder?
    @ObservationIgnored var environment = ProcessInfo.processInfo.environment
    @ObservationIgnored var shellPath: String?
    @ObservationIgnored var remote: (@MainActor (_ folder: URL?, _ draft: String?, _ history: String?) -> any TerminalSession)?
    @ObservationIgnored var held: (@MainActor () -> String?)?
    @ObservationIgnored var left: (@MainActor () async -> [any TerminalSession])?
    @ObservationIgnored private var finding = false
    private(set) var focusSerial = 0
    @ObservationIgnored private(set) var focusPending = false

    init(folder: URL) {
        self.folder = folder
        held = { MacSides.shared.held(folder) }
    }
    var active: TerminalEntry? { entries.first { $0.id == selected } }

    func title(of entry: TerminalEntry) -> String {
        let base = entry.title
        guard entry.customTitle == nil else { return base }
        let earlier = entries.prefix { $0 !== entry }.filter { $0.customTitle == nil && $0.title == base }.count
        return earlier == 0 ? base : "\(base) \(earlier + 1)"
    }
    var workingCount: Int { entries.filter { $0.session?.hasWork == true }.count }

    func toggle() {
        if isOpen { hide() } else if entries.isEmpty { openFirst() } else {
            rememberFocus()
            focusPending = true
            isOpen = true
            focusSerial += 1
            UILog.event("terminal-show", ["count": "\(entries.count)"])
        }
    }

    func hide() {
        let wasRenaming = renaming != nil
        finishRename(commit: true, restoreFocus: false)
        focusPending = false
        restoreFocus(force: wasRenaming)
        isOpen = false
        UILog.event("terminal-hide", ["count": "\(entries.count)"])
    }

    private func openFirst() {
        guard let left else {
            newShell()
            return
        }
        guard !finding else { return }
        finding = true
        Task { @MainActor [weak self] in
            let kept = await left()
            guard let self else { return kept.forEach { $0.leave() } }
            self.finding = false
            guard self.entries.isEmpty else {
                for session in kept {
                    let entry = TerminalEntry(shell: session)
                    entry.view.suspendsRenderingWhenNotVisible = self.suspendsRenderingWhenNotVisible
                    self.entries.append(entry)
                }
                return
            }
            guard !kept.isEmpty else {
                self.newShell()
                return
            }
            for session in kept {
                let entry = TerminalEntry(shell: session)
                entry.view.suspendsRenderingWhenNotVisible = self.suspendsRenderingWhenNotVisible
                self.entries.append(entry)
            }
            self.select(self.entries[0])
            UILog.event("terminal-left", ["count": "\(kept.count)"])
        }
    }

    @discardableResult func newShell(draft: String? = nil, history: String? = nil, folder start: URL? = nil) -> TerminalEntry {
        let session: any TerminalSession
        if let remote { session = remote(start, draft, history) }
        else if let why = held?() { session = HeldShell(why) }
        else { session = TerminalShell(folder: start ?? folder, draft: draft, history: history, executable: shellPath, environment: environment) }
        let entry = TerminalEntry(shell: session)
        entry.view.suspendsRenderingWhenNotVisible = suspendsRenderingWhenNotVisible
        entries.append(entry)
        select(entry)
        UILog.event("terminal-new", ["id": entry.id.uuidString, "prepared": "\(draft != nil)"])
        return entry
    }

    func open(_ command: ActiveCommand, from chat: Chat) {
        var transaction = Transaction(animation: nil)
        transaction.disablesAnimations = true
        withTransaction(transaction) { chat.agentMap.close() }
        if command.isLive {
            if let entry = entries.first(where: { $0.chat === chat && $0.original?.id == command.id }) {
                select(entry)
            } else {
                let entry = TerminalEntry(command: command, chat: chat)
                entry.view.suspendsRenderingWhenNotVisible = suspendsRenderingWhenNotVisible
                entries.append(entry)
                select(entry)
            }
            UILog.event("terminal-command", ["command": command.id, "chat": chat.id.uuidString, "live": "true"])
        } else {
            Task { [weak self, weak chat] in
                guard let chat else { return }
                let tail = await chat.commandTail(command.id, lines: TerminalShell.scrollback, maxBytes: UInt64(Layout.Terminal.historyBytes))
                guard let self else { return }
                self.newShell(draft: command.command ?? command.title,
                              history: TerminalHistory.text(chat.commands.command(command.id) ?? command, tail: tail))
                UILog.event("terminal-command", ["command": command.id, "chat": chat.id.uuidString, "live": "false",
                                                 "lines": "\(tail?.lines.count ?? -1)"])
            }
        }
    }

    func select(_ entry: TerminalEntry) {
        let wasRenaming = renaming != nil
        finishRename(commit: true, restoreFocus: false)
        if !wasRenaming { rememberFocus() }
        focusPending = true
        selected = entry.id
        isOpen = true
        focusSerial += 1
    }

    func startRename(_ entry: TerminalEntry) {
        guard entries.contains(where: { $0 === entry }) else { return }
        if renaming == nil { rememberFocus() }
        finishRename(commit: true, restoreFocus: false)
        selected = entry.id
        isOpen = true
        focusPending = false
        nameDraft = title(of: entry)
        renaming = entry.id
    }

    func finishRename(commit: Bool, restoreFocus: Bool = true) {
        guard let id = renaming else { return }
        renaming = nil
        let clean = nameDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        nameDraft = ""
        if commit, !clean.isEmpty { entries.first(where: { $0.id == id })?.rename(clean) }
        if restoreFocus, selected == id {
            focusPending = true
            focusSerial += 1
        }
    }

    func requestClose(_ entry: TerminalEntry) {
        guard entry.session?.hasWork == true else { return close(entry) }
        let window = self.window
        Task { @MainActor in
            guard await Self.confirm(working: 1, in: window), entries.contains(where: { $0 === entry }) else { return }
            close(entry)
        }
    }

    func close(_ entry: TerminalEntry) {
        let wasRenaming = renaming == entry.id
        if wasRenaming { finishRename(commit: false, restoreFocus: false) }
        if entries.count == 1 { restoreFocus(force: wasRenaming) }
        entry.session?.close(immediately: false)
        entry.output?.updateUiClosed()
        let index = entries.firstIndex { $0 === entry } ?? 0
        entries.removeAll { $0 === entry }
        if selected == entry.id { selected = entries.isEmpty ? nil : entries[min(index, entries.count - 1)].id }
        if entries.isEmpty { isOpen = false }
        focusPending = !entries.isEmpty
        focusSerial += 1
        UILog.event("terminal-close", ["id": entry.id.uuidString])
    }

    func detach(_ chat: Chat) {
        for entry in entries where entry.chat === chat { entry.detach() }
    }

    func shutdown(immediately: Bool = false, leaving: Bool = false) {
        finishRename(commit: false, restoreFocus: false)
        for entry in entries {
            if leaving { entry.session?.leave() } else { entry.session?.close(immediately: immediately) }
            entry.output?.updateUiClosed()
        }
        entries = []
        selected = nil
        focusPending = false
        isOpen = false
    }

    func appliedFocus(_ serial: Int) {
        if focusSerial == serial { focusPending = false }
    }

    private func ownsFocus(_ responder: NSResponder?) -> Bool {
        guard let view = responder as? NSView else { return false }
        return entries.contains { view === $0.view || view.isDescendant(of: $0.view) }
    }
    private func rememberFocus() {
        if let responder = window?.firstResponder, !ownsFocus(responder) { returnResponder = responder }
    }
    private func restoreFocus(force: Bool = false) {
        guard force || ownsFocus(window?.firstResponder) else { return }
        if let view = returnResponder as? NSView, view.window === window { window?.makeFirstResponder(view) }
        else { window?.makeFirstResponder(nil) }
    }

    static func confirm(working: Int, in window: NSWindow? = nil) async -> Bool {
        guard working > 0 else { return true }
        return await KoreAsk.confirm(
            working == 1 ? "A terminal is running a command" : "\(working) terminals are running commands",
            detail: "Closing stops these commands and ends the window's shells.",
            yes: "Stop and Close", danger: true, cancelFirst: true, key: "close-terminals", in: window)
    }
}

private struct TerminalPanelKey: EnvironmentKey {
    static let defaultValue: TerminalPanel? = nil
}
extension EnvironmentValues {
    var terminalPanel: TerminalPanel? {
        get { self[TerminalPanelKey.self] }
        set { self[TerminalPanelKey.self] = newValue }
    }
}

extension Layout {
    enum Terminal {
        static let height: CGFloat = 240
        static let minimum: CGFloat = 120
        static let chatMinimum: CGFloat = 120
        @MainActor static var header: CGFloat { Zoom.pt(32) }
        static let sash: CGFloat = 6
        @MainActor static var listWidth: CGFloat { Zoom.pt(150) }
        static let side = Space.xxxl
        static let top = Space.sm
        static let tailLines = 500
        static let historyLines = 20_000
        static let historyBytes = OutputFollower.defaultMaxBytes

        static func fitting(_ wanted: CGFloat, available: CGFloat, maximized: Bool) -> CGFloat {
            let maximum = max(0, available - chatMinimum)
            return min(maximum, max(minimum, maximized ? maximum : wanted))
        }
    }
}

extension StoryID {
    package enum Terminal {
        package static let panel = StoryID(.terminal, "panel")
        package static let newShell = StoryID(.terminal, "new")
        package static let close = StoryID(.terminal, "close")
        package static let hide = StoryID(.terminal, "hide")
        package static let maximize = StoryID(.terminal, "maximize")
        package static let sash = StoryID(.terminal, "sash")
        package static let output = StoryID(.terminal, "output")
        package static let title = StoryID(.terminal, "title")
        package static let rename = StoryID(.terminal, "rename")
        package static let nameField = StoryID(.terminal, "name")
        package static let stop = StoryID(.terminal, "stop")
        package static func entry(_ id: UUID) -> StoryID { StoryID(.terminal, "entry", key: id.uuidString) }
        package static func running(_ command: String) -> StoryID { StoryID(.terminal, "running", key: command) }
    }
}
