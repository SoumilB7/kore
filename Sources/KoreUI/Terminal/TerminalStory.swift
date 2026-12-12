import AppKit
import Darwin
import KoreCore

extension Workspace {
    package func storyOpenCommands() { activeTab.chat?.agentMap.open() }

    package func storyPrepareTerminals(shell: String? = nil, slowStart: Double = 0) throws {
        let config = folder.appendingPathComponent(".terminal-test", isDirectory: true)
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
        let wait = slowStart > 0 ? "sleep \(slowStart)\n" : ""
        try (wait + "PROMPT='ready> '\nRPROMPT=''\n").write(to: config.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)
        try (wait + "PS1='ready> '\nunset PROMPT_COMMAND\n").write(to: config.appendingPathComponent(".bash_profile"), atomically: true, encoding: .utf8)
        terminals.shellPath = shell
        terminals.suspendsRenderingWhenNotVisible = false
        terminals.environment = ["HOME": config.path, "ZDOTDIR": config.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8"]
    }

    package var storyTerminal: (open: Bool, count: Int, shell: Bool, text: String, focused: Bool, foreground: Int, id: UUID?) {
        let entry = terminals.active
        return (terminals.isOpen, terminals.entries.count, entry?.session != nil,
                entry.map { String(decoding: $0.view.getBufferAsData(), as: UTF8.self) } ?? "",
                entry.map { window?.firstResponder === $0.view } ?? false, terminals.workingCount, entry?.id)
    }
    package static var storyTerminalBoard: NSPasteboard { TerminalClipboard.board }
    package func storyTerminalSelectAll() { terminals.active?.view.selectAll() }
    package var storyTerminalCaret: (x: CGFloat, cell: CGFloat)? {
        guard let view = terminals.active?.view else { return nil }
        let policy = view.bidiHostPolicy
        view.bidiHostPolicy = policy
        let font = view.font
        let cell = ("W" as NSString).size(withAttributes: [.font: font]).width
        return (view.caretFrame.minX, cell)
    }
    package var storyTerminalLines: [String] {
        storyTerminal.text.split(separator: "\n", omittingEmptySubsequences: false).map { String($0).replacingOccurrences(of: "\\s+$", with: "", options: .regularExpression) }
    }
    package func storySelectTerminal(_ id: UUID) {
        if let entry = terminals.entries.first(where: { $0.id == id }) { terminals.select(entry) }
    }
    package var storyTerminalTitle: String? { terminals.active.map(terminals.title(of:)) }
    package var storyTerminalIDs: [UUID] { terminals.entries.map(\.id) }

    package func storyPaintTerminal() {
        guard let view = terminals.active?.view else { return }
        view.needsDisplay = true
        view.display()
    }
    package func storyTerminalVisible() { terminals.windowVisible = true }
    package var storyTerminalSide: CGFloat { Layout.Terminal.side }
    package var storyTerminalColumnsFit: Bool {
        guard let view = terminals.active?.view else { return false }
        let used = view.getOptimalFrameSize().width
        return used > 0 && used <= view.bounds.width + 0.5
    }
    package var storyTerminalChildren: [ProcessChild] { terminals.entries.compactMap { $0.shell?.child } }
    package var storyTerminalHeight: CGFloat { terminals.height }
    package var storyExplorerWidth: CGFloat { explorerWidth }
    package static var storyExplorerRange: ClosedRange<CGFloat> { Layout.Explorer.minWidth...Layout.Explorer.maxWidth }
    package static var storyExplorerOwnWidth: CGFloat { Layout.Explorer.width }
    package var storyTerminalMaximized: Bool { terminals.maximized }
    package var storyTerminalFontSize: CGFloat? { terminals.active?.view.font.pointSize }

    package func storyTerminalClick(rows: Int, column: Int, caretColumn: Int, count: Int = 1, option: Bool = false) {
        guard let view = terminals.active?.view, let window = view.window else { return }
        let policy = view.bidiHostPolicy
        view.bidiHostPolicy = policy
        let caret = view.caretFrame
        let left = caret.minX - CGFloat(caretColumn) * caret.width
        let y = caret.midY + CGFloat(rows) * caret.height * (view.isFlipped ? 1 : -1)
        let point = view.convert(CGPoint(x: left + (CGFloat(column) + 0.5) * caret.width, y: y), to: nil)
        for n in 1...count {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                guard let event = NSEvent.mouseEvent(
                    with: type, location: point, modifierFlags: option ? .option : [], timestamp: ProcessInfo.processInfo.systemUptime,
                    windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: n, pressure: type == .leftMouseDown ? 1 : 0)
                else { continue }
                if window.isKeyWindow { window.sendEvent(event); continue }
                if type == .leftMouseDown {
                    if window.firstResponder !== view { window.makeFirstResponder(view) }
                    view.mouseDown(with: event)
                } else {
                    view.mouseUp(with: event)
                }
            }
        }
    }
    package var storyTerminalSelection: String? { terminals.active?.view.getSelection() }
    package func storyTerminalKey(code: UInt16, characters: String, bare: String, flags: NSEvent.ModifierFlags) {
        guard let window = terminals.active?.view.window else { return }
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            guard let event = NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: characters, charactersIgnoringModifiers: bare,
                isARepeat: false, keyCode: code)
            else { continue }
            NSApp.sendEvent(event)
        }
    }
    package func storyTerminalCompose(marked: String, text: String) {
        guard let view = terminals.active?.view else { return }
        let none = NSRange(location: NSNotFound, length: 0)
        view.setMarkedText(marked, selectedRange: NSRange(location: marked.utf16.count, length: 0), replacementRange: none)
        view.insertText(text, replacementRange: none)
    }
    package var storyTerminalScroll: (position: Double, can: Bool)? { terminals.active.map { ($0.view.scrollPosition, $0.view.canScroll) } }
    package func storyTerminalScrollUp(_ lines: Int) { terminals.active?.view.scrollUp(lines: lines) }
    package func storyNarrowWindow(by points: CGFloat) {
        guard let window else { return }
        var size = window.contentLayoutRect.size
        size.width -= points
        window.setContentSize(size)
    }
}
