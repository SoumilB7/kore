import AppKit
import Darwin
import KoreCore
import Observation
import SwiftTerm
import SwiftUI

@MainActor @Observable
final class TerminalShell: NSObject, LocalProcessTerminalViewDelegate, TerminalSession {
    let id = UUID()
    private(set) var title: String
    private(set) var ended = false
    private(set) var failure: String?
    @ObservationIgnored let view: KoreLocalTerminalView
    @ObservationIgnored private(set) var child: ProcessChild?
    @ObservationIgnored let folder: URL
    @ObservationIgnored private let executable: String
    @ObservationIgnored private let arguments: [String]
    @ObservationIgnored private(set) var environment: [String: String]
    @ObservationIgnored private var startup: TerminalDraft?
    @ObservationIgnored private var history: String?
    @ObservationIgnored private var started = false
    @ObservationIgnored private var closed = false
    @ObservationIgnored private(set) var guardLines: [String] = []

    init(folder: URL, draft: String? = nil, history: String? = nil, executable: String? = nil, arguments: [String] = ["-l"],
         environment: [String: String] = ProcessInfo.processInfo.environment) {
        self.folder = folder
        self.history = history
        var environment = environment
        self.executable = draft != nil ? "/bin/zsh" : (executable ?? Self.loginShell)
        self.arguments = arguments
        self.environment = environment
        title = URL(fileURLWithPath: self.executable).lastPathComponent
        view = KoreLocalTerminalView(frame: CGRect(x: 0, y: 0, width: 760, height: 220),
                                        font: Self.font,
                                        options: TerminalOptions(scrollback: Self.scrollback))
        super.init()
        if let draft {
            do {
                let startup = try TerminalDraft(draft, environment: environment)
                startup.apply(to: &environment)
                self.startup = startup
            } catch {
                failure = "Couldn't prepare the command. Open a new terminal to try again."
                ended = true
            }
        }
        environment["TERM"] = "xterm-256color"
        environment["COLORTERM"] = "truecolor"
        environment = CLIExecutable.withoutHostSession(environment)
        environment["CODEX_THREAD_ID"] = nil
        environment.merge(GuardOwner.terminal(id.uuidString).variables) { $1 }
        self.environment = environment
        view.processDelegate = self
        view.guardClipboard()
        ShellKeys.prepare(view)
        Self.style(view)
    }

    var terminalView: TerminalView { view }

    static var loginShell: String {
        guard let entry = getpwuid(getuid()), let shell = entry.pointee.pw_shell else { return "/bin/zsh" }
        let path = String(cString: shell)
        return path.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: path) ? path : "/bin/zsh"
    }

    func start() {
        guard !started, !closed, !ended else { return }
        started = true
        if let history { view.feed(text: history) }
        history = nil
        let started = Disclaim.wrap(executable, arguments)
        view.startProcess(executable: started.executable, args: started.arguments,
                          environment: environment.map { "\($0.key)=\($0.value)" }, currentDirectory: folder.path)
        if view.process.shellPid > 1 {
            let pid = view.process.shellPid
            child = ProcessChild(pid)
            GuardRoots.shared.register(pid, start: GuardDarwin.start(pid), owner: .terminal(id.uuidString))
            ResourceGuardApp.register(self)
        }
        UILog.event("terminal-start", ["id": id.uuidString, "pid": child.map { String($0.pid) }])
    }

    var hasForegroundWork: Bool {
        guard let child, child.alive else { return false }
        if child.hasForegroundWork(terminal: view.process.childfd) { return true }
        guard let current = child.executable else { return false }
        if URL(fileURLWithPath: current).resolvingSymlinksInPath().path
            != URL(fileURLWithPath: executable).resolvingSymlinksInPath().path { return true }
        // A shell builtin may keep the shell's pid/group; its line editor sets noncanonical mode only at the prompt.
        var settings = termios()
        return tcgetattr(view.process.childfd, &settings) == 0 && settings.c_lflag & tcflag_t(ICANON) != 0
    }

    var hasWork: Bool {
        guard let child, child.alive else { return false }
        return hasForegroundWork || !child.descendants().isEmpty
    }

    func showGuardLine(_ line: String) {
        guardLines.append(line)
        view.feed(text: "\r\n\u{1B}[33m\(line)\u{1B}[0m\r\n")
    }

    func close(immediately: Bool = false) {
        guard !closed else { return }
        closed = true
        UILog.event("terminal-stop", ["id": id.uuidString, "immediate": "\(immediately)"])
        child?.close(signal: SIGHUP, immediately: immediately)
        view.terminate()
        view.updateUiClosed()
        startup = nil
    }

    func setTerminalTitle(source: LocalProcessTerminalView, title: String) {
        let plain = title.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }
        let text = String(String.UnicodeScalarView(plain)).prefix(120)
        if !text.isEmpty { self.title = String(text) }
    }
    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}
    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}
    func processTerminated(source: TerminalView, exitCode: Int32?) {
        UILog.event("terminal-exit", ["id": id.uuidString, "code": exitCode.map { String($0) }])
        if let child { GuardRoots.shared.ended(child.pid) }
        ended = true
        startup = nil
    }
    func processFailedToStart(source: TerminalView, error: LocalProcessError) {
        UILog.event("terminal-start-failed", ["id": id.uuidString])
        failure = "Couldn't start the shell. Open a new terminal to try again."
        ended = true
        startup = nil
    }

    static let scrollback = 5_000
    static var font: NSFont { font(Zoom.shared.scale) }
    nonisolated static func font(_ scale: CGFloat) -> NSFont {
        NSFont.monospacedSystemFont(ofSize: Zoom.pt(Zoom.terminalBase, scale: scale), weight: .regular)
    }

    static func follow(_ view: TerminalView, scale: CGFloat) {
        let size = Zoom.pt(Zoom.terminalBase, scale: scale)
        guard abs(view.font.pointSize - size) > 0.001 else { return }
        view.font = font(scale)
    }

    static func style(_ view: TerminalView) {
        view.nativeBackgroundColor = NSColor(Theme.background)
        view.nativeForegroundColor = NSColor(Theme.text)
        view.caretColor = NSColor(Theme.accent)
        view.selectedTextBackgroundColor = NSColor(Theme.Selection.active)
        view.suspendsRenderingWhenNotVisible = true
    }
}
