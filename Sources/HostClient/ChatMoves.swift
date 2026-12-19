import Foundation
import KoreCore
import LinkProtocol
import src

package struct MovedChat: Codable, Sendable, Equatable {
    package var alias: String
    package var boxChat: String
    package var boxFolder: String
    package var macFolder: String
    package var provider: String
    package var session: String
    package var gen: Int
    package var title: String?
    package var mirrored: Int?
    package var rolledBack: Bool?
    var move: String?

    package init(alias: String, boxChat: String, boxFolder: String, macFolder: String, provider: String, session: String, gen: Int, title: String? = nil) {
        self.alias = alias
        self.boxChat = boxChat
        self.boxFolder = boxFolder
        self.macFolder = macFolder
        self.provider = provider
        self.session = session
        self.gen = gen
        self.title = title
    }
}

@MainActor
package final class MovedChats {
    package static let shared = MovedChats()
    package private(set) var all: [MovedChat] = []
    private var url: URL
    package var root: URL { url.deletingLastPathComponent() }
    package var changed: (() -> Void)?

    package init(root: URL = HostCache.root()) {
        url = root.appendingPathComponent("moves.json")
        if let data = try? Data(contentsOf: url) { all = (try? JSONDecoder().decode([MovedChat].self, from: data)) ?? [] }
    }

    package func use(_ root: URL) {
        url = root.appendingPathComponent("moves.json")
        all = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode([MovedChat].self, from: $0) } ?? []
    }

    package func session(_ id: String) -> MovedChat? { all.first { $0.session == id } }
    package func boxChat(_ alias: String, _ id: String) -> MovedChat? { all.first { $0.alias == alias && $0.boxChat == id } }

    @discardableResult
    package func keep(_ moved: MovedChat) -> Bool {
        let was = all
        all.removeAll { $0.session == moved.session || ($0.alias == moved.alias && $0.boxChat == moved.boxChat) }
        all.append(moved)
        guard save() else {
            all = was
            return false
        }
        return true
    }

    package func forget(session: String) {
        all.removeAll { $0.session == session }
        save()
    }

    func noteMirrored(_ session: String, _ count: Int) {
        guard let at = all.firstIndex(where: { $0.session == session }), all[at].mirrored != count else { return }
        all[at].mirrored = count
        save()
    }

    func noteRolledBack(_ session: String) {
        guard let at = all.firstIndex(where: { $0.session == session }), all[at].rolledBack != true else { return }
        all[at].rolledBack = true
        save()
    }

    @discardableResult
    private func save() -> Bool {
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(all).write(to: url, options: .atomic)
        } catch {
            return false
        }
        changed?()
        return true
    }
}

package struct MoveFailure: Error, Equatable, Sendable {
    package var line: String
    package var code: ResultCode?
    package init(_ line: String, _ code: ResultCode? = nil) {
        self.line = line
        self.code = code
    }
}

package struct MoveCost: Sendable, Equatable {
    package var rsyncSent = 0
    package var rsyncReceived = 0
    package var linkBytes = 0
    package var files = 0
}

extension HostConnection {
    package func move(_ kind: ControlKind, _ args: ControlArgs, resend: Bool = false) async -> MoveResult {
        var size = 0
        let (result, raw) = await commandRaw({ id in
            let data = HostWire.command(id: id, .control(kind, args))
            size = data.count
            return data
        }, resend: resend)
        lastMoveBytes = size + (raw?.count ?? 0)
        if let raw, let decoded = try? JSONDecoder().decode(MoveResult.self, from: raw) { return decoded }
        return MoveResult(id: result.id, ok: result.ok, code: result.code, message: result.message)
    }

    package var moves: Bool { caps.contains("move") }
}

@MainActor
package struct ChatMoves {
    package let connection: HostConnection
    package let box: SyncBox
    package var env: [String: String] = ProcessInfo.processInfo.environment
    var askFlush: @MainActor (HostConnection, String) async -> MoveResult = { await $0.move(.syncFlush, ControlArgs(folder: $1)) }
    package var staging: URL
    package var name: String
    package var store: MovedChats
    package var progress: (@MainActor (_ bytes: Int64, _ total: Int64?) -> Void)?
    package var stopper: Spawn?
    package var noted: (@MainActor (String?) -> Void)?
    package var pollEvery: Duration = .seconds(2)
    package var rollbackPoint: (_ session: String) -> String? = { RollbackPoints.at($0) }
    package var keepRollbackPoint: (_ at: String?, _ session: String) -> Void = { at, session in
        if let at { RollbackPoints.set(at, for: session) } else { RollbackPoints.forget(session) }
    }

    func rollbackPoint(_ provider: String, session: String) -> String? {
        provider == ProviderDescriptor.claude.id ? LinkMoves.rollbackPoint(rollbackPoint(session)) : nil
    }

    func keepRollbackPoint(_ at: String?, provider: String, session: String) {
        guard provider == ProviderDescriptor.claude.id else { return }
        keepRollbackPoint(LinkMoves.rollbackPoint(at), session)
    }

    package init(connection: HostConnection, box: SyncBox, staging: URL? = nil, name: String? = nil, store: MovedChats? = nil) {
        self.connection = connection
        self.box = box
        self.staging = staging ?? connection.cache.folder.appendingPathComponent("moves", isDirectory: true)
        self.name = name ?? Host.current().localizedName ?? "this Mac"
        self.store = store ?? .shared
    }

    package static func macFolder(_ boxFolder: String, pair: SyncPair) -> String? {
        guard SyncPairs.within(boxFolder, pair.box) else { return nil }
        let rest = boxFolder.dropFirst(pair.box.count)
        return pair.mac + rest
    }

    package static func boxFolder(_ macFolder: String, pair: SyncPair) -> String? {
        guard SyncPairs.within(macFolder, pair.mac) else { return nil }
        return pair.box + macFolder.dropFirst(pair.mac.count)
    }

    func local(_ provider: String, session: String, folder: String, known: String? = nil) -> SessionFiles.Found {
        provider == ProviderDescriptor.codex.id
            ? SessionFiles.codex(session, known: known, env: env)
            : SessionFiles.claude(session, folder: folder, env: env)
    }

    func localRoot(_ provider: String, folder: String) -> URL {
        provider == ProviderDescriptor.codex.id
            ? SessionFiles.codexSessions(env)
            : SessionFiles.claudeProjects(env).appendingPathComponent(ClaudeHistory.projectKey(for: URL(fileURLWithPath: folder)))
    }

    package func flush(
        folder: String, sync: HostSync?, wait: TimeInterval = 30, refused: (@MainActor (String) -> Void)? = nil, progress: (@MainActor (Int) -> Void)? = nil
    ) async -> Bool {
        guard let sync else { return false }
        sync.go()
        let end = Date().addingTimeInterval(wait)
        var box: MoveResult?, asked = Date.distantPast
        while true {
            if let why = sync.stalled {
                refused?(why)
                return false
            }
            if box?.settled != true, Date().timeIntervalSince(asked) >= reask {
                let answer = await askFlush(connection, folder)
                (box, asked) = (answer, Date())
                if answer.watching == false, sync.watchId != nil || !sync.isRunning {
                    refused?(sync.notice ?? "\(NodeNames.name(connection.alias)) isn't watching this folder")
                    return false
                }
            }
            let left = (box?.settled == true ? 0 : max(box?.pending ?? 0, 1)) + sync.unsettled
            progress?(left)
            if left == 0 { return true }
            guard Date() < end else { return false }
            try? await Task.sleep(for: .milliseconds(100))
        }
    }

    var reask: TimeInterval = 0.5

    package struct Brought: Sendable, Equatable {
        package var moved: MovedChat
        package var title: String?
        package var settings: ChatSettings
        package var whole = true
        package var cost: MoveCost

        package var modelId: String? { settings.modelId }
        package var effort: String? { settings.effort }
        package var mode: String? { settings.mode }
    }

    package func bring(chatId: String, gen: Int, boxFolder: String, pair: SyncPair, stop: Bool = false) async -> Result<Brought, MoveFailure> {
        guard let mac = Self.macFolder(boxFolder, pair: pair) else { return .failure(MoveFailure("No folder pair")) }
        return await bring(chatId: chatId, gen: gen, boxFolder: boxFolder, macFolder: mac, stop: stop)
    }

    package func bring(chatId: String, gen: Int, boxFolder: String, macFolder mac: String, stop: Bool = false) async -> Result<Brought, MoveFailure> {
        var cost = MoveCost()
        let moveId = UUID().uuidString.lowercased()
        let staged: Staged
        switch await stage(chatId: chatId, gen: gen, boxFolder: boxFolder, macFolder: mac, moveId: moveId, stop: stop, seed: true, cost: &cost) {
        case .failure(let failure):
            if failure.code != .staleGen { await unstage(chatId: chatId, gen: gen, moveId: moveId) }
            return .failure(failure)
        case .success(let made): staged = made
        }
        switch await install(staged, cost: &cost) {
        case .success(var brought):
            brought.cost = cost
            return .success(brought)
        case .failure(let failure):
            if !store.all.contains(where: { $0.alias == connection.alias && $0.boxChat == chatId && $0.session == staged.info.sessionId && $0.gen > gen }) {
                await unstage(chatId: chatId, gen: gen, moveId: moveId, reclaim: true)
            }
            return .failure(failure)
        }
    }

    package struct Staged: Codable, Sendable, Equatable {
        package var info: MoveInfo
        package var chatId: String
        var gen: Int
        package var boxFolder: String
        package var macFolder: String
        var ready: URL
        var files: [String]

        package init(info: MoveInfo, chatId: String, gen: Int, boxFolder: String, macFolder: String, ready: URL, files: [String]) {
            (self.info, self.chatId, self.gen, self.boxFolder, self.macFolder, self.ready, self.files) = (info, chatId, gen, boxFolder, macFolder, ready, files)
        }
    }

    package func stage(chatId: String, gen: Int, boxFolder root: String, macFolder rootMac: String, moveId: String) async -> Result<Staged, MoveFailure> {
        var cost = MoveCost()
        return await stage(chatId: chatId, gen: gen, boxFolder: root, macFolder: rootMac, moveId: moveId, stop: true, seed: true, cost: &cost)
    }

    func stage(
        chatId: String, gen: Int, boxFolder root: String, macFolder rootMac: String, moveId: String, stop: Bool, seed: Bool, cost: inout MoveCost
    ) async -> Result<Staged, MoveFailure> {
        let prepared = await connection.move(
            .chatRelease, ControlArgs(chatId: chatId, phase: MovePhase.prepare.rawValue, gen: gen, moveId: moveId, stop: stop ? true : nil, host: name))
        cost.linkBytes += connection.lastMoveBytes
        guard prepared.ok, let info = prepared.move else { return .failure(MoveFailure(prepared.message ?? "Couldn't move it", prepared.code)) }
        let boxFolder = info.folders.first { SyncPairs.within($0, root) } ?? root
        let mac = Self.macFolder(boxFolder, pair: SyncPair(mac: rootMac, alias: connection.alias, box: root)) ?? rootMac
        let files = info.files.filter(SessionFiles.plain)
        guard !files.isEmpty else { return .failure(MoveFailure("Nothing to move", .goneSession)) }
        guard let digests = info.digests else { return .failure(MoveFailure(Self.oldBoxLine(connection.alias))) }
        let landing = staging.appendingPathComponent(moveId + "-copy", isDirectory: true)
        let ready = staging.appendingPathComponent(moveId, isDirectory: true)
        guard (try? SessionFiles.restore(ready)) != nil else { return .failure(MoveFailure("Couldn't put back the session kept here")) }
        try? FileManager.default.removeItem(at: landing)
        try? FileManager.default.removeItem(at: ready)
        try? FileManager.default.createDirectory(at: landing, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: landing) }
        let here = local(info.provider, session: info.sessionId, folder: mac)
        var seeded = false
        if seed, !here.files.isEmpty {
            seeded = (try? FolderRewrite(from: Self.spellings(mac), to: boxFolder).files(here.files, from: here.root, to: landing)) != nil
        }
        progress?(0, info.bytes)
        let pulled = await rsync(
            files: files, from: box.spec(info.root + "/"), to: landing.path + "/", landing: Self.bytes(landing), whole: true, options: seeded ? HostSync.converge : [])
        cost.rsyncSent += pulled.sent
        cost.rsyncReceived += pulled.received
        guard pulled.ok else { return .failure(MoveFailure("Couldn't copy the session: \(pulled.said)")) }
        let copied = SessionFiles.bytes(SessionFiles.Found(root: landing, files: files))
        if let bytes = info.bytes, copied != bytes { return .failure(MoveFailure(Self.changedLine)) }
        let check = digests.filter { files.contains($0.key) }
        guard check.count == files.count, await FileBytes.off({ SessionFiles.matches(landing, check) }) else { return .failure(MoveFailure(Self.changedLine)) }
        do {
            try FolderRewrite(from: info.folders, to: SessionFiles.real(mac)).files(files, from: landing, to: ready)
        } catch {
            return .failure(MoveFailure("Couldn't stage the session here"))
        }
        guard await FileBytes.off({ SessionFiles.intact(ready, files, provider: info.provider) }) else { return .failure(MoveFailure(Self.torn)) }
        cost.files = files.count
        return .success(Staged(info: info, chatId: chatId, gen: gen, boxFolder: boxFolder, macFolder: mac, ready: ready, files: files))
    }

    package func install(_ staged: Staged) async -> Result<Brought, MoveFailure> {
        var cost = MoveCost()
        return await install(staged, cost: &cost)
    }

    func install(_ staged: Staged, cost: inout MoveCost) async -> Result<Brought, MoveFailure> {
        let info = staged.info
        guard staged.files.allSatisfy({ FileManager.default.fileExists(atPath: staged.ready.appendingPathComponent($0).path) }) else {
            if let done = store.all.first(where: { $0.alias == connection.alias && $0.boxChat == staged.chatId && $0.session == info.sessionId && $0.gen > staged.gen }) {
                return .success(Brought(moved: done, title: info.title, settings: Self.carried(info), whole: info.settings != nil, cost: MoveCost()))
            }
            return .failure(MoveFailure("The copy here is gone", .goneSession))
        }
        let committed = await connection.move(
            .chatRelease, ControlArgs(chatId: staged.chatId, phase: MovePhase.commit.rawValue, gen: staged.gen, moveId: info.moveId, host: name), resend: true)
        cost.linkBytes += connection.lastMoveBytes
        guard committed.ok, let owner = committed.owner else { return .failure(MoveFailure(committed.message ?? "\(NodeNames.name(connection.alias)) didn't hand it over", committed.code)) }
        let root = localRoot(info.provider, folder: staged.macFolder)
        do {
            try SessionFiles.replace(staged.files, from: staged.ready, into: root)
        } catch {
            return .failure(MoveFailure("Couldn't place the session here: \(error.localizedDescription)"))
        }
        var moved = MovedChat(
            alias: connection.alias, boxChat: staged.chatId, boxFolder: staged.boxFolder, macFolder: staged.macFolder, provider: info.provider,
            session: info.sessionId, gen: owner.gen, title: info.title)
        moved.mirrored = 0
        moved.move = info.moveId
        guard store.keep(moved) else {
            try? SessionFiles.restore(staged.ready)
            return .failure(MoveFailure("Couldn't save the move here"))
        }
        SessionFiles.settle(staged.ready)
        keepRollbackPoint(info.rollbackAt, provider: info.provider, session: info.sessionId)
        try? FileManager.default.removeItem(at: staged.ready)
        HostLog.event(connection.alias, "move here", ["chat": staged.chatId, "files": String(staged.files.count), "switch": "true"])
        return .success(Brought(moved: moved, title: info.title, settings: Self.carried(info), whole: info.settings != nil, cost: MoveCost()))
    }

    static let changedLine = "The session changed while it copied · try again"
    static let torn = "The session's last row didn't copy whole · try again"
    static func oldBoxLine(_ alias: String) -> String { "Update kore-host on \(NodeNames.name(alias)) to move this chat" }

    package static func recover(hosts: URL = HostCache.root(), store: MovedChats = .shared) {
        let fm = FileManager.default
        for base in [hosts, hosts.deletingLastPathComponent().appendingPathComponent("nodes", isDirectory: true)] {
            for host in (try? fm.contentsOfDirectory(at: base, includingPropertiesForKeys: nil)) ?? [] {
                let moves = host.appendingPathComponent("moves", isDirectory: true)
                for kept in (try? fm.contentsOfDirectory(at: moves, includingPropertiesForKeys: nil)) ?? [] where kept.lastPathComponent.hasSuffix("-before") {
                    let ready = moves.appendingPathComponent(String(kept.lastPathComponent.dropLast("-before".count)), isDirectory: true)
                    if store.all.contains(where: { $0.move == ready.lastPathComponent }) {
                        SessionFiles.settle(ready)
                    } else if (try? SessionFiles.restore(ready)) == nil {
                        HostLog.note(host.lastPathComponent, "move restore failed", ready.lastPathComponent)
                    }
                }
            }
        }
    }

    static func carried(_ info: MoveInfo) -> ChatSettings {
        var settings = (info.settings ?? ChatSettings(modelId: info.modelId, effort: info.effort, mode: info.mode)).linkable
        settings.at = nil
        settings.changed = nil
        return settings
    }

    @discardableResult
    package func unstage(chatId: String, gen: Int, moveId: String, reclaim: Bool = false) async -> Bool {
        var args = ControlArgs(chatId: chatId, phase: MovePhase.abort.rawValue, gen: gen, moveId: moveId)
        if reclaim { args.reclaim = true }
        let answer = await connection.move(.chatRelease, args)
        guard answer.ok || !reclaim else { return false }
        try? FileManager.default.removeItem(at: staging.appendingPathComponent(moveId, isDirectory: true))
        return answer.ok
    }

    package func sessionBytes(provider: String, session: String, folder: String) -> Int64 { SessionFiles.bytes(local(provider, session: session, folder: folder)) }

    static func spellings(_ folder: String) -> [String] {
        let real = SessionFiles.real(folder)
        return real == folder ? [folder] : [folder, real]
    }

    package struct SentBack: Sendable, Equatable {
        package var chatId: String
        package var cost: MoveCost
        package var settings: ChatSettings
        package var notes: [String]
    }

    package func sendBack(_ moved: MovedChat, title: String?, settings: ChatSettings, mirrored: Int?) async -> Result<SentBack, MoveFailure> {
        var cost = MoveCost()
        let moveId = UUID().uuidString.lowercased()
        let base = ControlArgs(chatId: moved.boxChat, provider: moved.provider, sessionId: moved.session, gen: moved.gen, moveId: moveId, host: name)
        var prepare = base
        prepare.phase = MovePhase.prepare.rawValue
        prepare.from = moved.macFolder
        let prepared = await connection.move(.chatAdopt, prepare)
        cost.linkBytes += connection.lastMoveBytes
        guard prepared.ok, let info = prepared.move else { return .failure(MoveFailure(prepared.message ?? "Couldn't send it back", prepared.code)) }
        func abort(_ line: String) async -> Result<SentBack, MoveFailure> {
            var args = base
            args.phase = MovePhase.abort.rawValue
            _ = await connection.move(.chatAdopt, args)
            return .failure(MoveFailure(line))
        }
        let found = local(moved.provider, session: moved.session, folder: moved.macFolder)
        guard !found.files.isEmpty else { return await abort("The session isn't on this Mac") }
        guard let digests = await FileBytes.off({ SessionFiles.digests(found) }) else { return await abort("Couldn't read the session here") }
        progress?(0, SessionFiles.bytes(found))
        let pushed = await rsync(files: found.files, from: found.root.path + "/", to: box.spec(info.root + "/"))
        cost.rsyncSent += pushed.sent
        cost.rsyncReceived += pushed.received
        cost.files = found.files.count
        guard pushed.ok else { return await abort("Couldn't copy the session: \(pushed.said)") }
        var commit = base
        commit.phase = MovePhase.commit.rawValue
        commit.digests = digests
        commit.folder = moved.boxFolder
        commit.folders = Self.spellings(moved.macFolder)
        var notes: [String] = []
        let said = settings.said(to: connection, provider: moved.provider, notes: &notes).linkable
        commit.title = title
        commit.modelId = said.modelId
        commit.level = said.effort
        commit.mode = said.mode
        commit.settings = said
        commit.seq = mirrored
        commit.rollbackAt = rollbackPoint(moved.provider, session: moved.session)
        let adopted = await connection.move(.chatAdopt, commit, resend: true)
        cost.linkBytes += connection.lastMoveBytes
        guard adopted.ok, let chatId = adopted.chatId else { return .failure(MoveFailure(adopted.message ?? "\(NodeNames.name(connection.alias)) didn't take it", adopted.code)) }
        store.forget(session: moved.session)
        ChatMirrors.shared.ended(session: moved.session)
        HostLog.event(connection.alias, "move back", ["chat": chatId, "files": String(found.files.count), "bytes": String(cost.rsyncSent)])
        if let note = adopted.message { notes.append(note) }
        return .success(SentBack(chatId: chatId, cost: cost, settings: adopted.settings?.linkable ?? said.withoutDraft, notes: notes))
    }

    package struct StagedSend: Codable, Sendable, Equatable {
        var moved: MovedChat
        var moveId: String
        var sent: ArsenalRecord.Message?
        var digests: [String: String]?

        package init(moved: MovedChat, moveId: String, sent: ArsenalRecord.Message? = nil, digests: [String: String]? = nil) {
            (self.moved, self.moveId, self.sent, self.digests) = (moved, moveId, sent, digests)
        }
    }

    func sendArgs(_ moved: MovedChat, _ moveId: String) -> ControlArgs {
        ControlArgs(chatId: moved.boxChat.isEmpty ? nil : moved.boxChat, provider: moved.provider, sessionId: moved.session, gen: moved.gen, moveId: moveId, host: name)
    }

    package func stageSend(_ moved: MovedChat, moveId: String) async -> Result<StagedSend, MoveFailure> {
        var prepare = sendArgs(moved, moveId)
        prepare.phase = MovePhase.prepare.rawValue
        prepare.from = moved.macFolder
        let prepared = await connection.move(.chatAdopt, prepare)
        guard prepared.ok, let info = prepared.move else { return .failure(MoveFailure(prepared.message ?? "Couldn't send it", prepared.code)) }
        let found = local(moved.provider, session: moved.session, folder: moved.macFolder)
        guard !found.files.isEmpty else { return .failure(MoveFailure("The session isn't on this Mac", .goneSession)) }
        guard let digests = await FileBytes.off({ SessionFiles.digests(found) }) else { return .failure(MoveFailure("Couldn't read the session here")) }
        progress?(0, SessionFiles.bytes(found))
        let pushed = await rsync(files: found.files, from: found.root.path + "/", to: box.spec(info.root + "/"), whole: true)
        guard pushed.ok else { return .failure(MoveFailure("Couldn't copy the session: \(pushed.said)")) }
        return .success(StagedSend(moved: moved, moveId: moveId, digests: digests))
    }

    package func finishSend(_ staged: StagedSend, title: String?, settings: ChatSettings, mirrored: Int?) async -> Result<SentBack, MoveFailure> {
        let moved = staged.moved
        var commit = sendArgs(moved, staged.moveId)
        commit.phase = MovePhase.commit.rawValue
        if let digests = staged.digests {
            commit.digests = digests
        } else {
            let found = local(moved.provider, session: moved.session, folder: moved.macFolder)
            guard !found.files.isEmpty, let digests = await FileBytes.off({ SessionFiles.digests(found) }) else {
                return .failure(MoveFailure("Couldn't read the session here"))
            }
            commit.digests = digests
        }
        commit.folder = moved.boxFolder
        commit.folders = Self.spellings(moved.macFolder)
        var notes: [String] = []
        let said = settings.said(to: connection, provider: moved.provider, notes: &notes).linkable
        commit.title = title
        commit.modelId = said.modelId
        commit.level = said.effort
        commit.mode = said.mode
        commit.settings = said
        commit.seq = mirrored
        commit.rollbackAt = rollbackPoint(moved.provider, session: moved.session)
        commit.sent = staged.sent
        let adopted = await connection.move(.chatAdopt, commit, resend: true)
        guard adopted.ok, let chatId = adopted.chatId else { return .failure(MoveFailure(adopted.message ?? "\(NodeNames.name(connection.alias)) didn't take it", adopted.code)) }
        store.forget(session: moved.session)
        ChatMirrors.shared.ended(session: moved.session)
        HostLog.event(connection.alias, "move back", ["chat": chatId, "switch": "true"])
        if let note = adopted.message { notes.append(note) }
        return .success(SentBack(chatId: chatId, cost: MoveCost(), settings: adopted.settings?.linkable ?? said.withoutDraft, notes: notes))
    }

    package func unsend(_ staged: StagedSend) async {
        var args = sendArgs(staged.moved, staged.moveId)
        args.phase = MovePhase.abort.rawValue
        _ = await connection.move(.chatAdopt, args)
    }

    package func send(
        session: String, provider: String, from macFolder: String, to boxFolder: String, title: String?, settings: ChatSettings
    ) async -> Result<SentBack, MoveFailure> {
        let moved = MovedChat(alias: connection.alias, boxChat: "", boxFolder: boxFolder, macFolder: macFolder, provider: provider, session: session, gen: 0, title: title)
        return await sendBack(moved, title: title, settings: settings, mirrored: nil)
    }

    static func bytes(_ folder: URL) -> @MainActor () async -> Int64? {
        let path = folder.path
        return { await Task.detached(priority: .utility) { CarryCount.mac(path)?.bytes }.value }
    }

    private func plain(status: Int32, said: String) -> String {
        guard said != "Cancelled" else { return said }
        HostLog.note(box.alias, "move copy stopped", "exit \(status): " + said)
        return box.stopped(status: status, said: said)
    }

    struct Copied {
        var ok: Bool
        var said: String
        var sent = 0
        var received = 0
    }

    func rsync(
        files: [String], from: String, to: String, landing: (@MainActor () async -> Int64?)? = nil, whole: Bool = false, options: [String] = []
    ) async -> Copied {
        guard box.overPipe else { return await rsyncNow(files: files, from: from, to: to, landing: landing, whole: whole, options: options) }
        let (alias, noted) = (box.alias, noted)
        let waiter = Task { @MainActor in await PipeSlots.shared.take(alias) { noted?(PipeSlots.waitingLine($0)) } }
        stopper?.whenStopped { waiter.cancel() }
        guard await waiter.value else { return Copied(ok: false, said: "Cancelled") }
        defer { PipeSlots.shared.give(alias) }
        noted?(nil)
        return await rsyncNow(files: files, from: from, to: to, landing: landing, whole: whole, options: options)
    }

    private func rsyncNow(
        files: [String], from: String, to: String, landing: (@MainActor () async -> Int64?)? = nil, whole: Bool = false, options: [String] = []
    ) async -> Copied {
        let list = staging.appendingPathComponent("list-\(UUID().uuidString).txt")
        try? FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: list.path, contents: Data(files.map { $0 + "\n" }.joined().utf8))
        defer { try? FileManager.default.removeItem(at: list) }
        let arguments = ["-az", "--stats", "--files-from=" + list.path] + options + box.rsyncOptions(false) + [from, to]
        var copied: Copied
        var out: String
        if progress != nil || stopper != nil {
            let (spawn, reader, meter, tail) = (stopper ?? Spawn(), RsyncReader(), CarryMeter(), OutputTail())
            let progress = progress
            let connection = connection
            let ticker = Task { @MainActor in
                var last: Int64 = -1
                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(250))
                    let now = meter.value
                    if now != last, !Task.isCancelled {
                        last = now
                        progress?(now, nil)
                        connection.bulkMoved()
                    }
                }
            }
            let poll = landing.map { LandedPoll.start(every: pollEvery, into: meter, measure: $0) }
            let said = await spawn.run(
                [["/usr/bin/rsync", "--progress"] + arguments],
                output: {
                    meter.set(reader.feed($0))
                    tail.append($0)
                })
            ticker.cancel()
            poll?.cancel()
            progress?(meter.value, nil)
            copied = Copied(ok: said == nil, said: said.map { plain(status: spawn.lastStatus, said: $0) } ?? "")
            out = tail.text
        } else {
            let output = await SyncProcess.run("/usr/bin/rsync", arguments)
            let ok = whole ? output.status == 0 : [0, 24].contains(output.status)
            copied = Copied(ok: ok, said: ok ? output.said : plain(status: output.status, said: output.said))
            out = output.out
        }
        for line in out.split(whereSeparator: \.isNewline) where line.hasPrefix("sent ") {
            let words = line.split(separator: " ").map { $0.replacingOccurrences(of: ",", with: "") }
            if words.count > 4 {
                copied.sent = Int(words[1]) ?? 0
                copied.received = Int(words[4]) ?? 0
            }
        }
        return copied
    }
}

final class OutputTail: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    func append(_ piece: Data) {
        lock.withLock {
            data.append(piece)
            if data.count > 16 * 1024 { data = Data(data.suffix(8 * 1024)) }
        }
    }
    var text: String { lock.withLock { String(decoding: data, as: UTF8.self) } }
}
