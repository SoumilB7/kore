import AppKit
import Darwin
import Foundation
import KoreCore
@testable import src
import SwiftTerm
import Testing

@testable import KoreUI

@Suite("window terminals", .serialized) @MainActor
struct TerminalTests {
    private func temporary() throws -> URL {
        _ = NSApplication.shared
        let folder = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("terminal-test-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }
    private func environment(_ folder: URL) -> [String: String] {
        ["HOME": folder.path, "ZDOTDIR": folder.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8"]
    }
    private func text(_ shell: TerminalShell) -> String {
        String(decoding: shell.view.getBufferAsData(), as: UTF8.self)
    }
    private func send(_ text: String, to shell: TerminalShell) {
        shell.view.process.send(data: Array(text.utf8)[...])
    }
    private func until(_ check: () -> Bool, seconds: Double = 30) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if check() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return check()
    }

    @Test func ptyStartsInTheWindowFolderAndResizes() async throws {
        _ = NSApplication.shared
        let folder = try temporary()
        defer { try? FileManager.default.removeItem(at: folder) }
        let shell = TerminalShell(folder: folder, executable: "/bin/zsh", arguments: ["-f", "-i"], environment: environment(folder))
        defer { shell.close(immediately: true) }
        shell.start()
        #expect(shell.child?.alive == true)
        send("pwd -P > cwd; test -t 0 && printf yes > tty-result\n", to: shell)
        #expect(await until {
            guard let cwd = try? String(contentsOf: folder.appendingPathComponent("cwd"), encoding: .utf8) else { return false }
            let actual = URL(fileURLWithPath: cwd.trimmingCharacters(in: .whitespacesAndNewlines))
            return actual.resolvingSymlinksInPath().path == folder.resolvingSymlinksInPath().path
                && (try? String(contentsOf: folder.appendingPathComponent("tty-result"), encoding: .utf8)) == "yes"
        })
        shell.view.frame.size = CGSize(width: 1100, height: 340)
        shell.view.layoutSubtreeIfNeeded()
        let size = shell.view.terminalStateSnapshot().dimensions
        send("printf 'size:'; stty size\n", to: shell)
        #expect(await until { text(shell).contains("size:\(size.rows) \(size.cols)") })
        send("exit\n", to: shell)
        #expect(await until { shell.ended })
        #expect(shell.child?.alive == false)
    }

    @Test func controlCStopsTheForegroundJobAndKeepsTheShell() async throws {
        let folder = try temporary()
        defer { try? FileManager.default.removeItem(at: folder) }
        let shell = TerminalShell(folder: folder, executable: "/bin/zsh", arguments: ["-f", "-i"], environment: environment(folder))
        shell.start()
        defer { shell.close(immediately: true) }
        send("sleep 30\n", to: shell)
        #expect(await until {
            shell.child?.hasForegroundWork(terminal: shell.view.process.childfd) == true && (shell.child?.descendants().count ?? 0) > 0
        })
        let owned = try #require(shell.child).descendants()
        send("\u{03}", to: shell)
        #expect(await until { !shell.hasForegroundWork && owned.allSatisfy { !$0.alive } })
        #expect(shell.child?.alive == true)
        send("echo 'back-at-prompt'\n", to: shell)
        #expect(await until { text(shell).contains("back-at-prompt") })
    }

    @Test func preparedMultilineCommandWaitsForReturn() async throws {
        let folder = try temporary()
        defer { try? FileManager.default.removeItem(at: folder) }
        try "PROMPT='ready> '\nRPROMPT=''\n".write(to: folder.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)
        let marker = folder.appendingPathComponent("ran")
        let control = folder.appendingPathComponent("control")
        let draft = "printf '%s' '\u{03}\u{04}\u{1b}[201~' > '\(control.path)'\nprintf safe > '\(marker.path)'\nprintf 'second line'"
        let shell = TerminalShell(folder: folder, draft: draft, environment: environment(folder))
        defer { shell.close(immediately: true) }
        shell.start()
        #expect(await until { text(shell).contains("second line") && text(shell).contains("ready>") })
        #expect(!FileManager.default.fileExists(atPath: marker.path))
        #expect(!FileManager.default.fileExists(atPath: control.path))
        send("\r", to: shell)
        #expect(await until { FileManager.default.fileExists(atPath: marker.path) })
        #expect(try String(contentsOf: marker, encoding: .utf8) == "safe")
        #expect(try Data(contentsOf: control) == Data("\u{03}\u{04}\u{1b}[201~".utf8))
        shell.close()
        #expect(await until { shell.child?.alive != true })
    }

    @Test func closingEndsForegroundAndBackgroundGroupsOnly() async throws {
        let folder = try temporary()
        defer { try? FileManager.default.removeItem(at: folder) }
        let unrelated = Process()
        unrelated.executableURL = URL(fileURLWithPath: "/bin/sleep")
        unrelated.arguments = ["30"]
        try unrelated.run()
        defer { if unrelated.isRunning { unrelated.terminate() }; unrelated.waitUntilExit() }
        let shell = TerminalShell(folder: folder, executable: "/bin/zsh", arguments: ["-f", "-i"], environment: environment(folder))
        shell.start()
        defer { shell.close(immediately: true) }
        send("sleep 30 &\nsleep 30\n", to: shell)
        #expect(await until { shell.hasForegroundWork && (shell.child?.descendants().count ?? 0) >= 2 })
        let owned = try #require(shell.child).descendants()
        let groups = Set(owned.map { getpgid($0.pid) })
        #expect(groups.count >= 2)
        shell.close()
        #expect(await until { shell.child?.alive != true && owned.allSatisfy { !$0.alive } })
        #expect(unrelated.isRunning)
    }

    @Test func aBackgroundJobAsksBeforeClosingEvenAtThePrompt() async throws {
        let folder = try temporary()
        defer { try? FileManager.default.removeItem(at: folder) }
        try "PROMPT='ready> '\nRPROMPT=''\n".write(to: folder.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)
        let shell = TerminalShell(folder: folder, environment: environment(folder))
        shell.start()
        defer { shell.close(immediately: true) }
        #expect(await until { text(shell).contains("ready>") && !shell.hasWork })
        send("sleep 30 &\n", to: shell)
        #expect(await until { !shell.hasForegroundWork && shell.hasWork && (shell.child?.descendants().count ?? 0) > 0 })
        let owned = try #require(shell.child).descendants()
        shell.close()
        #expect(await until { owned.allSatisfy { !$0.alive } })
    }

    @Test func aLongShellBuiltinStillCountsAsForegroundWork() async throws {
        let folder = try temporary()
        defer { try? FileManager.default.removeItem(at: folder) }
        try "PROMPT='ready> '\nRPROMPT=''\n".write(to: folder.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)
        let shell = TerminalShell(folder: folder, environment: environment(folder))
        shell.start()
        defer { shell.close(immediately: true) }
        #expect(await until { text(shell).contains("ready>") && !shell.hasForegroundWork })
        send("while true; do :; done\n", to: shell)
        #expect(await until { shell.hasForegroundWork })
        #expect(shell.child?.descendants().isEmpty == true)
        send("\u{03}", to: shell)
        #expect(await until { !shell.hasForegroundWork })
    }

    @Test func anExecInTheShellStillCountsAsForegroundWork() async throws {
        let folder = try temporary()
        defer { try? FileManager.default.removeItem(at: folder) }
        let shell = TerminalShell(folder: folder, executable: "/bin/zsh", arguments: ["-f", "-i"], environment: environment(folder))
        shell.start()
        defer { shell.close(immediately: true) }
        send("exec /bin/sleep 30\n", to: shell)
        #expect(await until { shell.child?.executable == "/bin/sleep" })
        #expect(shell.hasForegroundWork)
        shell.close(immediately: true)
        #expect(await until { shell.child?.alive != true })
    }

    @Test func quitFinishesForegroundJobsAndPendingTerminalCloses() async throws {
        let folder = try temporary()
        defer { try? FileManager.default.removeItem(at: folder) }
        let shell = TerminalShell(folder: folder, executable: "/bin/zsh", arguments: ["-f", "-i"], environment: environment(folder))
        let closedBeforeQuit = TerminalShell(folder: folder, executable: "/bin/zsh", arguments: ["-f", "-i"], environment: environment(folder))
        shell.start()
        closedBeforeQuit.start()
        defer { shell.close(immediately: true); closedBeforeQuit.close(immediately: true); ProcessChild.finishClosing() }
        let script = "/bin/sh -c 'trap \"\" HUP TERM; sleep 30 & wait'\n"
        send(script, to: shell)
        send(script, to: closedBeforeQuit)
        #expect(await until { shell.hasForegroundWork && closedBeforeQuit.hasForegroundWork
            && (shell.child?.descendants().count ?? 0) >= 2 && (closedBeforeQuit.child?.descendants().count ?? 0) >= 2 })
        let owned = try #require(shell.child).descendants() + #require(closedBeforeQuit.child).descendants()
        closedBeforeQuit.close()
        shell.close(immediately: true)
        ProcessChild.finishClosing()
        #expect(await until { shell.child?.alive != true && closedBeforeQuit.child?.alive != true && owned.allSatisfy { !$0.alive } })
    }

    @Test func panelPersistsAcrossTabsAndCloseEndsHiddenShells() async throws {
        let folder = try temporary()
        defer { try? FileManager.default.removeItem(at: folder) }
        let workspace = Workspace(folder: folder, restore: false)
        workspace.terminals.environment = environment(folder)
        let entry = workspace.terminals.newShell()
        let shell = try #require(entry.shell)
        shell.start()
        workspace.terminals.hide()
        workspace.newTab()
        #expect(workspace.terminals.entries.first === entry)
        #expect(shell.child?.alive == true)
        workspace.closeAll()
        #expect(await until { shell.child?.alive != true })
        #expect(workspace.terminals.entries.isEmpty)
    }

    @Test func closingTheOwningChatEndsItsReadOnlyAttachment() throws {
        let folder = try temporary()
        defer { try? FileManager.default.removeItem(at: folder) }
        let chat = Chat(provider: .claude, folder: folder, modeMemory: ModeMemory(defaults: nil))
        let command = ActiveCommand(id: "owned", kind: .shell, title: "A task", command: "sleep 30", startedAt: .now, owner: .main)
        let panel = TerminalPanel(folder: folder)
        panel.open(command, from: chat)
        let entry = try #require(panel.active)
        #expect(entry.shell == nil)
        #expect(entry.command?.isLive == true)
        panel.detach(chat)
        #expect(entry.chat == nil)
        #expect(entry.command?.state == .ended)
        #expect(entry.command?.isLive == false)
        panel.shutdown()
    }

    @Test(arguments: [false, true])
    func aRunningCommandShowsAllItsOutputAndOnlyAppends(stream: Bool) async throws {
        let folder = try temporary()
        defer { try? FileManager.default.removeItem(at: folder) }
        let chat = Chat(provider: stream ? .codex : .claude, folder: folder, modeMemory: ModeMemory(defaults: nil))
        defer { chat.close() }
        let file = folder.appendingPathComponent("task.output")
        FileManager.default.createFile(atPath: file.path, contents: nil)
        let lines = (0..<500).map { "line \($0)\n" }
        func write(_ part: ArraySlice<String>) throws {
            if stream { chat.commands.apply(.commandOutput(id: "big", part.joined())); return }
            let handle = try FileHandle(forWritingTo: file)
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(part.joined().utf8))
            try handle.close()
        }
        chat.commands.apply(.commandStarted(ActiveCommand(id: "big", kind: .shell, title: "Count", command: "count 500", startedAt: .now,
                                                          owner: .main, output: stream ? .stream : .file(file.path))))
        try write(lines[0..<250])
        let panel = TerminalPanel(folder: folder)
        defer { panel.shutdown() }
        panel.open(try #require(chat.commands.command("big")), from: chat)
        let entry = try #require(panel.active)
        await entry.refreshOutput()
        for start in stride(from: 250, to: 500, by: 50) {
            try write(lines[start..<(start + 50)])
            await entry.refreshOutput()
            await entry.refreshOutput()
        }
        chat.commands.apply(.commandEnded(id: "big", .completed, at: .now))
        await entry.refreshOutput()
        let text = String(decoding: entry.view.getBufferAsData(kind: .normal), as: UTF8.self)
        #expect(entry.resets == 1)
        #expect(text.contains("line 0\n") && text.contains("line 249\n") && text.contains("line 499\n"))
        #expect(!text.contains("Earlier output cut"))
        #expect(!entry.waiting)
    }

    @Test(arguments: [false, true])
    func aQuietTailForAnHourCostsAlmostNothing(stream: Bool) async throws {
        let folder = try temporary()
        defer { try? FileManager.default.removeItem(at: folder) }
        let chat = Chat(provider: stream ? .codex : .claude, folder: folder, modeMemory: ModeMemory(defaults: nil))
        defer { chat.close() }
        let file = folder.appendingPathComponent("quiet.output")
        let output = (0..<2_000).map { "line \($0)\n" }.joined()
        try Data(output.utf8).write(to: file)
        chat.commands.apply(.commandStarted(ActiveCommand(id: "q", kind: .shell, title: "Serve", command: "serve", startedAt: .now,
                                                          owner: .main, output: stream ? .stream : .file(file.path))))
        if stream { chat.commands.apply(.commandOutput(id: "q", output)) }
        let panel = TerminalPanel(folder: folder)
        defer { panel.shutdown() }
        panel.open(try #require(chat.commands.command("q")), from: chat)
        let entry = try #require(panel.active)
        await entry.refreshOutput()
        let before = String(decoding: entry.view.getBufferAsData(kind: .normal), as: UTF8.self)
        let told = Told()
        withObservationTracking { _ = (entry.waiting, entry.truncated, entry.outputAvailable) } onChange: { told.set() }
        for _ in 0..<300 { await entry.refreshOutput() }
        #expect(entry.resets == 1 && !told.value)
        #expect(String(decoding: entry.view.getBufferAsData(kind: .normal), as: UTF8.self) == before)
        var follower = OutputFollower(maxBytes: Layout.Terminal.historyBytes)
        func step() -> OutputFollower.Step? { stream ? chat.commands.followStream("q", &follower) : follower.read(file) }
        _ = step()
        var quiet = true
        let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        for _ in 0..<300 where step() != OutputFollower.Step.none { quiet = false }
        let perTick = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start) / 1e9 / 300
        print("quiet tail (\(stream ? "stream" : "file")): \(String(format: "%.1f", perTick * 1e6)) µs CPU per 1 s tick")
        #expect(quiet)
        #expect(perTick < 0.001)
    }

    @Test func aRunningCommandWithNoOutputYetSaysSo() async throws {
        let folder = try temporary()
        defer { try? FileManager.default.removeItem(at: folder) }
        let chat = Chat(provider: .claude, folder: folder, modeMemory: ModeMemory(defaults: nil))
        defer { chat.close() }
        let file = folder.appendingPathComponent("quiet.output")
        FileManager.default.createFile(atPath: file.path, contents: nil)
        chat.commands.apply(.commandStarted(ActiveCommand(id: "quiet", kind: .shell, title: "Quiet", command: "make release", startedAt: .now,
                                                          owner: .main, output: .file(file.path))))
        let panel = TerminalPanel(folder: folder)
        defer { panel.shutdown() }
        panel.open(try #require(chat.commands.command("quiet")), from: chat)
        let entry = try #require(panel.active)
        await entry.refreshOutput()
        #expect(entry.waiting)
        try Data("done\n".utf8).write(to: file)
        await entry.refreshOutput()
        #expect(!entry.waiting)
    }

    @Test func customNamesStayWithTheirTerminalAndDefaultNamesKeepUpdating() throws {
        let folder = try temporary()
        defer { try? FileManager.default.removeItem(at: folder) }
        let panel = TerminalPanel(folder: folder)
        defer { panel.shutdown(immediately: true) }
        let first = panel.newShell(), shell = try #require(first.shell)
        let id = first.id, view = first.view
        panel.startRename(first)
        panel.nameDraft = "  API server  "
        panel.finishRename(commit: true)
        shell.setTerminalTitle(source: shell.view, title: "automatic shell title")
        #expect(first.title == "API server" && first.id == id && first.view === view)
        let other = panel.newShell()
        other.rename("Worker")
        panel.select(first)
        panel.hide()
        panel.toggle()
        #expect(panel.active === first && first.title == "API server" && other.title == "Worker")
        first.rename("")
        #expect(first.title == "automatic shell title" && first.customTitle == nil)
        panel.startRename(first)
        panel.nameDraft = "Discard"
        panel.finishRename(commit: false)
        #expect(first.title == "automatic shell title")
        panel.startRename(first)
        panel.nameDraft = "   "
        panel.finishRename(commit: true)
        #expect(first.title == "automatic shell title")
    }

    @Test func renamingReadOnlyOutputNeverChangesItsCommandOrInputAccess() throws {
        let folder = try temporary()
        defer { try? FileManager.default.removeItem(at: folder) }
        let chat = Chat(provider: .codex, folder: folder, modeMemory: ModeMemory(defaults: nil))
        defer { chat.close() }
        let command = ActiveCommand(id: "output", kind: .shell, title: "A command", command: "sleep 30", startedAt: .now, owner: .main)
        let panel = TerminalPanel(folder: folder)
        defer { panel.shutdown(immediately: true) }
        panel.open(command, from: chat)
        let entry = try #require(panel.active), view = entry.view
        panel.startRename(entry)
        panel.nameDraft = "Watch\noutput"
        panel.finishRename(commit: true)
        #expect(entry.title == "Watch output")
        #expect(entry.shell == nil && entry.view === view && entry.command?.id == command.id)
        #expect(entry.command?.command == "sleep 30" && entry.command?.isLive == true)
        panel.startRename(entry)
        panel.close(entry)
        #expect(panel.renaming == nil && panel.nameDraft.isEmpty && panel.entries.isEmpty)
    }

    @Test func anEndedCommandShowsItsLineOutputAndExitBeforeThePrompt() async throws {
        let folder = try temporary()
        defer { try? FileManager.default.removeItem(at: folder) }
        try "PROMPT='ready> '\nRPROMPT=''\n".write(to: folder.appendingPathComponent(".zshrc"), atomically: true, encoding: .utf8)
        var command = ActiveCommand(id: "c1", kind: .shell, title: "Build", command: "make site\u{1b}[2J", startedAt: Date(timeIntervalSince1970: 0),
                                    owner: .main, output: .stream)
        command.state = .failed(exit: 2)
        command.endedAt = Date(timeIntervalSince1970: 3)
        let history = TerminalHistory.text(command, tail: OutputTail(lines: ["one", "two"], truncated: true))
        #expect(TerminalHistory.status(command) == "exit 2 · 3s")
        #expect(!TerminalHistory.line(command).contains("\u{1b}"))
        let shell = TerminalShell(folder: folder, draft: "make site", history: history, environment: environment(folder))
        defer { shell.close(immediately: true) }
        shell.start()
        #expect(await until { text(shell).contains("ready>") })
        let screen = text(shell)
        let order = ["$ make site", "Earlier output cut", "one", "two", "exit 2 · 3s", "ready> make site"].map { screen.range(of: $0)?.lowerBound }
        #expect(order.allSatisfy { $0 != nil } && zip(order, order.dropFirst()).allSatisfy { $0! < $1! }, "\(screen)")
        command.state = .running
        #expect(TerminalHistory.status(command) == nil)
        #expect(TerminalHistory.text(command, tail: nil).contains("Output is no longer available"))
    }

    @Test func panelHeightAlwaysLeavesRoomForTheChat() {
        #expect(Layout.Terminal.fitting(240, available: 760, maximized: false) == 240)
        #expect(Layout.Terminal.fitting(900, available: 400, maximized: false) == 280)
        #expect(Layout.Terminal.fitting(1, available: 400, maximized: false) == 120)
        #expect(Layout.Terminal.fitting(240, available: 400, maximized: true) == 280)
    }

    @MainActor private final class Elsewhere: NSObject, TerminalSession {
        let id = UUID()
        var title = "bash"
        var ended = false
        var failure: String?
        let terminalView = TerminalView(frame: .zero)
        var hasWork: Bool { false }
        var started = 0
        var closed = 0
        var left = 0
        let folder: URL?
        init(_ folder: URL?) { self.folder = folder }
        func start() { started += 1 }
        func close(immediately: Bool) { closed += 1 }
        func leave() { left += 1 }
    }

    @MainActor private final class Gate {
        var asked = 0
        private var waiting: CheckedContinuation<Void, Never>?
        func wait() async {
            asked += 1
            await withCheckedContinuation { waiting = $0 }
        }
        func open() {
            waiting?.resume()
            waiting = nil
        }
    }

    private func settle(_ done: () -> Bool) async {
        for _ in 0..<10_000 where !done() { await Task.yield() }
    }

    @Test func aSecondPressWhileTheBoxListsItsShellsNeverEndsThem() async {
        let panel = TerminalPanel(folder: URL(fileURLWithPath: "/tmp"))
        let gate = Gate()
        let kept = [Elsewhere(nil), Elsewhere(nil)]
        panel.remote = { start, _, _ in Elsewhere(start) }
        panel.left = {
            await gate.wait()
            return kept
        }
        panel.toggle()
        await settle { gate.asked == 1 }
        panel.toggle()
        await settle { false }
        #expect(gate.asked == 1, "a second press asked the box again")
        panel.newShell()
        gate.open()
        await settle { panel.entries.count == 3 }
        #expect(panel.entries.count == 3)
        #expect(kept.allSatisfy { $0.closed == 0 && $0.left == 0 }, "a shell the box kept was ended")
    }

    @Test func aWindowClosedWhileTheBoxListsItsShellsLeavesThemRunning() async {
        var panel: TerminalPanel? = TerminalPanel(folder: URL(fileURLWithPath: "/tmp"))
        let gate = Gate()
        let kept = [Elsewhere(nil)]
        panel?.left = {
            await gate.wait()
            return kept
        }
        panel?.toggle()
        await settle { gate.asked == 1 }
        panel = nil
        gate.open()
        await settle { kept[0].left == 1 }
        #expect(kept[0].left == 1 && kept[0].closed == 0)
    }

    @Test func aRemoteWindowsShellsComeFromItsOwnSessions() throws {
        let folder = try temporary()
        defer { try? FileManager.default.removeItem(at: folder) }
        let panel = TerminalPanel(folder: folder)
        var made: [Elsewhere] = []
        panel.remote = { start, _, _ in
            let session = Elsewhere(start)
            made.append(session)
            return session
        }
        let first = panel.newShell()
        let second = panel.newShell(folder: folder.appendingPathComponent("src"))
        #expect(made.count == 2 && first.shell == nil && first.session === made[0])
        #expect(made[0].folder == nil && made[1].folder?.lastPathComponent == "src")
        #expect(panel.title(of: first) == "bash" && panel.title(of: second) == "bash 2")
        #expect(first.view === made[0].terminalView)
        panel.requestClose(first)
        #expect(made[0].closed == 1 && panel.entries.count == 1)
        made[1].ended = true
        panel.shutdown()
        #expect(made[1].closed == 1)
    }

    @Test func aBoxWindowsStandInPathsLeadBackToTheBox() {
        let box = BoxBinding(alias: "mybox", folder: "/home/me/app")
        #expect(box.boxPath(box.folderURL) == "/home/me/app")
        #expect(box.boxPath(box.standIn("/home/me/app/src/a.swift")) == "/home/me/app/src/a.swift")
        #expect(box.boxPath(URL(fileURLWithPath: "/Users/someone/elsewhere")) == "/home/me/app")
    }

    @Test func aTerminalsShellHoldsNoAgentCredential() {
        let folder = FileManager.default.temporaryDirectory
        var inherited = environment(folder)
        for (name, value) in ["KORE_AGENT_PASS": "chats-pass", "KORE_AGENT_SOCKET": "/tmp/kore.sock", "KORE_AGENT_CHAT": "c1", "KORE_AGENT_LATER": "x"] {
            inherited[name] = value
        }
        let shell = TerminalShell(folder: folder, executable: "/bin/zsh", arguments: ["-f"], environment: inherited)
        #expect(!shell.environment.keys.contains { $0.hasPrefix("KORE_AGENT_") }, "\(shell.environment.keys.sorted())")
        #expect(shell.environment["PATH"] == inherited["PATH"] && shell.environment["KORE_TERMINAL"] != nil)
        #expect(KoreReach.withoutAgentCredentials(inherited).keys.allSatisfy { !$0.hasPrefix("KORE_AGENT_") })
    }
}

private final class Told: @unchecked Sendable {
    private let lock = NSLock()
    private var told = false
    func set() { lock.withLock { told = true } }
    var value: Bool { lock.withLock { told } }
}
