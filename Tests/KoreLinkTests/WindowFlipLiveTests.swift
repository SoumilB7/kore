import Foundation
import HostClient
import KoreCore
@testable import KoreHost
import LinkProtocol
import Testing

@testable import KoreUI
@testable import src

extension ChatMoveWindowTests {
    @MainActor
    @Suite("A window flips between the box and this Mac, for real", .serialized)
    struct WindowFlipLiveTests {
        static let claudeSession = "7d1e3c40-0000-4000-8000-00000000f11a"
        static let codexSession = "019a0000-0000-4000-8000-00000000c0de"

        @MainActor final class Rig {
            let root: URL
            let folder: URL
            let mac: URL
            let paths: HostPaths
            var host: HostDaemon
            let grant: Grant
            let connection: HostConnection
            let store: MovedChats
            private let firstClaude: HostChat
            private let firstCodex: HostChat
            var claude: HostChat { host.chat(firstClaude.id) ?? firstClaude }
            var codex: HostChat { host.chat(firstCodex.id) ?? firstCodex }
            var restartAfter: SidePhase?
            var restartBeforeAdopting: Int?
            var restarts = 0
            let macEnv: [String: String]
            var resumedHere: [String] = []
            var openedBox: [String?] = []
            var dropCommitReply = 0
            var failInstallOf: String?
            var quitAfterInstallOf: String?
            private var restore: [() -> Void] = []

            init() throws {
                root = URL(fileURLWithPath: "/tmp/kfl-\(UUID().uuidString.prefix(6))")
                folder = root.appendingPathComponent("work")
                mac = root.appendingPathComponent("mac")
                for made in [folder, mac] { try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true) }
                paths = HostPaths(environment: [
                    "HOME": root.path, "XDG_STATE_HOME": root.appendingPathComponent("state").path,
                    "XDG_RUNTIME_DIR": root.appendingPathComponent("run").path, "XDG_CONFIG_HOME": root.appendingPathComponent("config").path,
                ])
                try HostConfig(folders: [folder.path]).save(paths.config)
                host = HostDaemon.forTest(paths: paths)
                try host.start()
                host.sessionEnv = [
                    "CLAUDE_CONFIG_DIR": root.appendingPathComponent("boxclaude").path, "CODEX_HOME": root.appendingPathComponent("boxcodex").path, "HOME": root.path,
                ]
                grant = try GrantStore(paths.grants).allow("laptop", control: .full, socket: paths.socket)
                firstClaude = try #require(host.newChat(folder: folder.path, provider: "claude", modelId: "haiku", title: "Plan", session: WindowFlipLiveTests.claudeSession))
                firstCodex = try #require(host.newChat(folder: folder.path, provider: "codex", modelId: nil, title: "Fix", session: WindowFlipLiveTests.codexSession))
                let real = SessionFiles.real(folder.path)
                let claudeFile = root.appendingPathComponent("boxclaude/projects").appendingPathComponent(ClaudeHistory.projectKey(for: folder))
                    .appendingPathComponent("\(WindowFlipLiveTests.claudeSession).jsonl")
                let codexFile = root.appendingPathComponent("boxcodex/sessions/2026/11/10/rollout-2026-11-10T06-29-00-\(WindowFlipLiveTests.codexSession).jsonl")
                for (file, text) in [(claudeFile, Self.claudeRows(real)), (codexFile, Self.codexRows(real))] {
                    try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try Data(text.utf8).write(to: file)
                }
                let socket = paths.socket.path, grant = grant
                connection = HostConnection(alias: "local", cache: HostCache(alias: "local", root: root.appendingPathComponent("cache"))) {
                    MoveDaemonTransport(path: socket, grant: grant)
                }
                HostConnection.adopt(connection)
                connection.retain()
                store = MovedChats(root: root.appendingPathComponent("hosts"))
                macEnv = [
                    "CLAUDE_CONFIG_DIR": root.appendingPathComponent("macclaude").path, "CODEX_HOME": root.appendingPathComponent("maccodex").path, "HOME": root.path,
                ]
                let ssh = try flipSSH(root)
                let (store, macEnv, staging) = (store, macEnv, root.appendingPathComponent("staging"))
                let saved = (ChatMoving.engine, ChatMoving.openLocal, ChatMoving.openBox, ChatMirrors.shared.store)
                let flipSaved = (WindowFlipping.journal, WindowFlipping.steps, WindowFlipping.busy, Workspace.resumeLanded)
                ChatPlaces.shared.use(store)
                ChatMirrors.shared.store = store
                ChatMoving.engine = { connection in
                    var moves = ChatMoves(connection: connection, box: ssh, staging: staging, name: "MacBook", store: store)
                    moves.env = macEnv
                    return moves
                }
                ChatMoving.openLocal = { _ in }
                ChatMoving.openBox = { [unowned self] _, id in openedBox.append(id) }
                WindowFlipping.journal = WindowFlips(root: root.appendingPathComponent("hosts"))
                WindowFlipping.busy = { _ in false }
                var steps = FlipSteps.live
                let live = steps
                steps.settle = { _, _, _ in nil }
                steps.side = { [unowned self] connection, phase, flip in
                    let answer = await live.side(connection, phase, flip)
                    if phase == restartAfter, answer.ok {
                        restartAfter = nil
                        await restartBox()
                    }
                    if phase == .commit, dropCommitReply > 0 {
                        dropCommitReply -= 1
                        return MoveResult(id: answer.id, ok: false, code: .busy, message: "The link dropped")
                    }
                    return answer
                }
                steps.installHere = { [unowned self] connection, staged in
                    if failInstallOf == staged.info.provider {
                        failInstallOf = nil
                        return .failure(MoveFailure("Kore quit"))
                    }
                    let installed = await live.installHere(connection, staged)
                    if quitAfterInstallOf == staged.info.provider {
                        quitAfterInstallOf = nil
                        return .failure(MoveFailure("Kore quit"))
                    }
                    return installed
                }
                steps.finishThere = { [unowned self] connection, flip, i, settings in
                    if restartBeforeAdopting == i {
                        restartBeforeAdopting = nil
                        await restartBox()
                    }
                    return await live.finishThere(connection, flip, i, settings)
                }
                WindowFlipping.steps = steps
                Workspace.resumeLanded = { [unowned self] chat, _ in
                    resumedHere.append(chat.sessionId ?? "")
                    return true
                }
                restore = [
                    {
                        (ChatMoving.engine, ChatMoving.openLocal, ChatMoving.openBox, ChatMirrors.shared.store) = saved
                        (WindowFlipping.journal, WindowFlipping.steps, WindowFlipping.busy, Workspace.resumeLanded) = flipSaved
                        ChatPlaces.shared.use(.shared)
                    },
                ]
            }

            func restartBox() async {
                let env = host.sessionEnv
                host.stop(restarting: true)
                host = HostDaemon.forTest(paths: paths)
                host.sessionEnv = env
                do { try host.start() } catch { Issue.record("the box didn't start again: \(error)") }
                restarts += 1
                _ = await ChatMoving.online(connection)
            }

            var boxChats: [HostChat] { host.chats.filter { SyncPaths.within(HostDaemon.standard($0.record.folder), HostDaemon.standard(folder.path)) } }

            func onTheMac(_ local: Workspace) -> Bool {
                let side = host.sides?.side(of: folder.path)?.side
                return side?.host == grant.name && side?.pending == nil && claude.isReplica && codex.isReplica
                    && local.tabs.compactMap { $0.chat?.sessionId } == [WindowFlipLiveTests.claudeSession, WindowFlipLiveTests.codexSession]
                    && WindowFlipping.journal.all.isEmpty
            }

            func onTheBox(_ local: Workspace) -> Bool {
                let side = host.sides?.side(of: folder.path)?.side
                return side?.onBox == true && side?.pending == nil && claude.ownedHere && codex.ownedHere
                    && HostDaemon.held(claude) == nil && HostDaemon.held(codex) == nil
                    && !local.tabs.contains { $0.chat?.sessionId != nil } && WindowFlipping.journal.all.isEmpty
            }

            func finish() {
                for undo in restore { undo() }
                connection.release()
                host.stop()
                try? FileManager.default.removeItem(at: root)
            }

            static func claudeRows(_ folder: String) -> String {
                (0..<6).map { i in
                    #"{"type":"user","message":{"role":"user","content":"step \#(i)"},"uuid":"u\#(i)","cwd":"\#(folder)","sessionId":"\#(WindowFlipLiveTests.claudeSession)"}"# + "\n"
                }.joined()
            }

            static func codexRows(_ folder: String) -> String {
                #"{"timestamp":"2026-11-10T06:29:00.000Z","type":"session_meta","payload":{"id":"\#(WindowFlipLiveTests.codexSession)","timestamp":"2026-11-10T06:29:00.000Z","cwd":"\#(folder)","originator":"codex_cli_rs","cli_version":"0.159.3","source":"vscode","model_provider":"openai"}}"#
                    + "\n"
            }

            var canonical: URL { AppModel.canonical(mac) }

            func boxWindow() -> Workspace {
                let box = BoxBinding(alias: "local", folder: folder.path)
                let window = Workspace(folder: box.folderURL, restore: false, box: box)
                box.workspace = window
                window.tabs = [(claude.id, Provider.claude), (codex.id, Provider.codex)].map { id, provider in
                    let tab = ChatTab()
                    tab.chat = Chat(
                        provider: provider, folder: box.folderURL, modeMemory: ModeMemory(defaults: nil), compactMemory: AutoCompactMemory(defaults: nil),
                        services: BoxChatServices(binding: box, chatId: id))
                    return tab
                }
                return window
            }

            func toMac(_ window: Workspace) -> WindowFlip {
                WindowFlip(
                    way: .toMac, alias: "local", box: folder.path, mac: canonical.standardizedFileURL.path, chats: WindowFlipping.boxChats(window.tabs),
                    front: codex.id)
            }

            func macFiles() -> [String] {
                let claudeDir = root.appendingPathComponent("macclaude/projects").appendingPathComponent(ClaudeHistory.projectKey(for: URL(fileURLWithPath: SessionFiles.real(canonical.path))))
                let claudeFile = claudeDir.appendingPathComponent("\(WindowFlipLiveTests.claudeSession).jsonl")
                let codex = SessionFiles.codex(WindowFlipLiveTests.codexSession, env: macEnv)
                return [try? String(contentsOf: claudeFile, encoding: .utf8), codex.files.first.flatMap { try? String(contentsOf: codex.root.appendingPathComponent($0), encoding: .utf8) }]
                    .map { $0 ?? "" }
            }
        }

        @Test func aWindowWithAClaudeAndACodexChatFlipsHereThroughALostReplyAndBack() async throws {
            let rig = try Rig()
            defer { rig.finish() }
            #expect(await ChatMoving.online(rig.connection))
            let local = Workspace(folder: rig.canonical, restore: false)
            let window = rig.boxWindow()
            rig.dropCommitReply = 1
            await WindowFlipping.run(rig.toMac(window), pair: nil, connection: rig.connection)

            #expect(rig.claude.isReplica && rig.codex.isReplica)
            #expect(rig.host.sides?.side(of: rig.folder.path)?.side.host == rig.grant.name)
            let sessions = local.tabs.compactMap { $0.chat?.sessionId }
            #expect(sessions == [Self.claudeSession, Self.codexSession])
            #expect(local.activeTab.chat?.sessionId == Self.codexSession)
            let files = rig.macFiles()
            #expect(files[0].contains(#""cwd":"\#(SessionFiles.real(rig.canonical.path))""#) && files[1].contains(SessionFiles.real(rig.canonical.path)))
            #expect(rig.host.apply(.send(chatId: rig.claude.id, text: "hi"), id: "s", control: .full) { _ in }?.code == .elsewhere)
            let new = rig.host.apply(.control(.chatNew, ControlArgs(provider: "claude", folder: rig.folder.path)), id: "n", control: .full) { _ in }
            #expect(new?.code == .elsewhere)
            #expect(rig.resumedHere.isEmpty && WindowFlipping.journal.all.isEmpty)

            let back = WindowFlip(way: .toBox, alias: "local", box: rig.folder.path, mac: rig.canonical.standardizedFileURL.path, chats: WindowFlipping.localChats(local.tabs))
            await WindowFlipping.run(back, pair: nil, connection: rig.connection)
            #expect(!local.tabs.contains { $0.chat?.sessionId != nil })
            #expect(rig.claude.ownedHere && rig.codex.ownedHere)
            #expect(rig.host.sides?.side(of: rig.folder.path)?.side.onBox == true && rig.host.sides?.side(of: rig.folder.path)?.side.gen == 2)
            #expect(Set(rig.openedBox.compactMap(\.self)) == [rig.claude.id, rig.codex.id])
            #expect(rig.store.all.isEmpty && WindowFlipping.journal.all.isEmpty)
            #expect(HostDaemon.held(rig.claude) == nil)
        }

        @Test func aFlipCutShortBetweenTheTwoInstallsFinishesFromItsJournalAndTheBoxNeverRunsEither() async throws {
            let rig = try Rig()
            defer { rig.finish() }
            #expect(await ChatMoving.online(rig.connection))
            let local = Workspace(folder: rig.canonical, restore: false)
            rig.failInstallOf = "codex"
            await WindowFlipping.run(rig.toMac(rig.boxWindow()), pair: nil, connection: rig.connection)
            let kept = try #require(WindowFlipping.journal.flip(mac: rig.canonical.standardizedFileURL.path))
            #expect(kept.stage == .committed && kept.chats.map(\.moved) == [true, false])
            #expect(rig.host.apply(.send(chatId: rig.codex.id, text: "hi"), id: "s", control: .full) { _ in }?.ok == false)
            let opened = local.tabs.compactMap { $0.chat?.sessionId }
            #expect(opened.isEmpty)

            await WindowFlipping.run(kept, pair: nil, connection: rig.connection)
            #expect(rig.claude.isReplica && rig.codex.isReplica)
            #expect(local.tabs.compactMap { $0.chat?.sessionId } == [Self.claudeSession, Self.codexSession])
            #expect(rig.macFiles().allSatisfy { !$0.isEmpty } && WindowFlipping.journal.all.isEmpty)
        }

        @Test func aFlipCutShortRightAfterAnInstallFinishesWithoutCopyingAgain() async throws {
            let rig = try Rig()
            defer { rig.finish() }
            #expect(await ChatMoving.online(rig.connection))
            let local = Workspace(folder: rig.canonical, restore: false)
            rig.quitAfterInstallOf = "claude"
            await WindowFlipping.run(rig.toMac(rig.boxWindow()), pair: nil, connection: rig.connection)
            let kept = try #require(WindowFlipping.journal.flip(mac: rig.canonical.standardizedFileURL.path))
            #expect(kept.stage == .committed && kept.chats.map(\.moved) == [false, false])

            await WindowFlipping.run(kept, pair: nil, connection: rig.connection)
            #expect(rig.claude.isReplica && rig.codex.isReplica)
            #expect(local.tabs.compactMap { $0.chat?.sessionId } == [Self.claudeSession, Self.codexSession])
            #expect(rig.macFiles().allSatisfy { !$0.isEmpty } && WindowFlipping.journal.all.isEmpty && rig.store.all.count == 2)
        }

        @Test func aBoxRestartedWhileTheFlipIsPendingEndsOnOneSideWithNothingHeld() async throws {
            let rig = try Rig()
            defer { rig.finish() }
            #expect(await ChatMoving.online(rig.connection))
            let local = Workspace(folder: rig.canonical, restore: false)
            rig.restartAfter = .prepare
            await WindowFlipping.run(rig.toMac(rig.boxWindow()), pair: nil, connection: rig.connection)
            #expect(rig.restarts == 1 && rig.boxChats.count == 2)
            #expect(rig.onTheMac(local) != rig.onTheBox(local), "mixed: \(String(describing: rig.host.sides?.side(of: rig.folder.path)))")
        }

        @Test func aBoxRestartedRightAfterTheCommitStillLandsEveryChatHere() async throws {
            let rig = try Rig()
            defer { rig.finish() }
            #expect(await ChatMoving.online(rig.connection))
            let local = Workspace(folder: rig.canonical, restore: false)
            rig.restartAfter = .commit
            await WindowFlipping.run(rig.toMac(rig.boxWindow()), pair: nil, connection: rig.connection)
            if let kept = WindowFlipping.journal.flip(mac: rig.canonical.standardizedFileURL.path) {
                await WindowFlipping.run(kept, pair: nil, connection: rig.connection)
            }
            #expect(rig.restarts == 1 && rig.onTheMac(local))
            #expect(rig.host.sides?.side(of: rig.folder.path)?.side.gen == 1)
            #expect(rig.macFiles().allSatisfy { !$0.isEmpty })
        }

        @Test func aBoxRestartedBetweenAdoptsTakesEveryChatBackOnce() async throws {
            let rig = try Rig()
            defer { rig.finish() }
            #expect(await ChatMoving.online(rig.connection))
            let local = Workspace(folder: rig.canonical, restore: false)
            await WindowFlipping.run(rig.toMac(rig.boxWindow()), pair: nil, connection: rig.connection)
            #expect(rig.onTheMac(local))
            rig.restartBeforeAdopting = 1
            let back = WindowFlip(way: .toBox, alias: "local", box: rig.folder.path, mac: rig.canonical.standardizedFileURL.path, chats: WindowFlipping.localChats(local.tabs))
            await WindowFlipping.run(back, pair: nil, connection: rig.connection)
            if let kept = WindowFlipping.journal.flip(mac: rig.canonical.standardizedFileURL.path) {
                await WindowFlipping.run(kept, pair: nil, connection: rig.connection)
            }
            #expect(rig.restarts == 1 && rig.onTheBox(local))
            #expect(rig.boxChats.count == 2, "\(rig.boxChats.map(\.id))")
            #expect(rig.host.sides?.side(of: rig.folder.path)?.side.gen == 2)
        }
    }
}

@MainActor
private func flipSSH(_ root: URL) throws -> SyncBox {
    let ssh = root.appendingPathComponent("fake-ssh")
    try Data("""
        #!/bin/sh
        while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do shift; done
        shift; shift
        exec /bin/sh -c "$*"
        """.utf8).write(to: ssh)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: ssh.path)
    return SyncBox.via(ssh.path, alias: "local", base: root.path)
}
