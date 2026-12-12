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

    package func keep(_ moved: MovedChat) {
        all.removeAll { $0.session == moved.session || ($0.alias == moved.alias && $0.boxChat == moved.boxChat) }
        all.append(moved)
        save()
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

    private func save() {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(all).write(to: url, options: .atomic)
        changed?()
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

    package func flush(folder: String, sync: HostSync?, wait: TimeInterval = 30, progress: (@MainActor (Int) -> Void)? = nil) async -> Bool {
        guard let sync else { return false }
        sync.hurry()
        let end = Date().addingTimeInterval(wait)
        let box = await connection.move(.syncFlush, ControlArgs(folder: folder))
        if box.watching == false { return false }
        var left = (box.pending ?? 0) + sync.unsettled
        while left > 0 || box.settled != true, Date() < end {
            progress?(left)
            try? await Task.sleep(for: .milliseconds(100))
            left = sync.unsettled
            if left == 0 { break }
        }
        progress?(left)
        return left == 0 && box.settled == true
    }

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
        let prepared = await connection.move(.chatRelease, ControlArgs(chatId: chatId, phase: MovePhase.prepare.rawValue, gen: gen, stop: stop ? true : nil))
        cost.linkBytes += connection.lastMoveBytes
        guard prepared.ok, let info = prepared.move else { return .failure(MoveFailure(prepared.message ?? "Couldn't move it", prepared.code)) }
        func abort(_ line: String) async -> Result<Brought, MoveFailure> {
            _ = await connection.move(.chatRelease, ControlArgs(chatId: chatId, phase: MovePhase.abort.rawValue, gen: gen, moveId: info.moveId))
            try? FileManager.default.removeItem(at: staging.appendingPathComponent(info.moveId))
            return .failure(MoveFailure(line))
        }
        let files = info.files.filter(SessionFiles.plain)
        guard !files.isEmpty else { return await abort("Nothing to move") }
        progress?(0, info.bytes)
        let stage = staging.appendingPathComponent(info.moveId, isDirectory: true)
        try? FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: stage) }
        let before = local(info.provider, session: info.sessionId, folder: mac)
        if !before.files.isEmpty, let boxWords = info.folders.first {
            _ = try? FolderRewrite(from: Self.spellings(mac), to: boxWords).files(before.files, from: before.root, to: stage)
        }
        let pulled = await rsync(files: files, from: box.spec(info.root + "/"), to: stage.path + "/", landing: Self.bytes(stage))
        cost.rsyncSent += pulled.sent
        cost.rsyncReceived += pulled.received
        guard pulled.ok else { return await abort("Couldn't copy the session: \(pulled.said)") }
        let root = localRoot(info.provider, folder: mac)
        do {
            try FolderRewrite(from: info.folders, to: SessionFiles.real(mac)).files(files, from: stage, to: root)
        } catch {
            return await abort("Couldn't place the session here")
        }
        cost.files = files.count
        let committed = await connection.move(.chatRelease, ControlArgs(chatId: chatId, phase: MovePhase.commit.rawValue, gen: gen, moveId: info.moveId, host: name))
        cost.linkBytes += connection.lastMoveBytes
        guard committed.ok, let owner = committed.owner else { return .failure(MoveFailure(committed.message ?? "\(NodeNames.name(connection.alias)) didn't hand it over", committed.code)) }
        var moved = MovedChat(
            alias: connection.alias, boxChat: chatId, boxFolder: boxFolder, macFolder: mac, provider: info.provider, session: info.sessionId, gen: owner.gen,
            title: info.title)
        moved.mirrored = 0
        store.keep(moved)
        keepRollbackPoint(info.rollbackAt, provider: info.provider, session: info.sessionId)
        HostLog.event(connection.alias, "move here", ["chat": chatId, "files": String(files.count), "bytes": String(cost.rsyncReceived)])
        var settings = (info.settings ?? ChatSettings(modelId: info.modelId, effort: info.effort, mode: info.mode)).linkable
        settings.at = nil
        settings.changed = nil
        return .success(Brought(moved: moved, title: info.title, settings: settings, whole: info.settings != nil, cost: cost))
    }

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
        progress?(0, SessionFiles.bytes(found))
        let pushed = await rsync(files: found.files, from: found.root.path + "/", to: box.spec(info.root + "/"))
        cost.rsyncSent += pushed.sent
        cost.rsyncReceived += pushed.received
        cost.files = found.files.count
        guard pushed.ok else { return await abort("Couldn't copy the session: \(pushed.said)") }
        var commit = base
        commit.phase = MovePhase.commit.rawValue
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

    func rsync(files: [String], from: String, to: String, landing: (@MainActor () async -> Int64?)? = nil) async -> Copied {
        guard box.overPipe else { return await rsyncNow(files: files, from: from, to: to, landing: landing) }
        let (alias, noted) = (box.alias, noted)
        let waiter = Task { @MainActor in await PipeSlots.shared.take(alias) { noted?(PipeSlots.waitingLine($0)) } }
        stopper?.whenStopped { waiter.cancel() }
        guard await waiter.value else { return Copied(ok: false, said: "Cancelled") }
        defer { PipeSlots.shared.give(alias) }
        noted?(nil)
        return await rsyncNow(files: files, from: from, to: to, landing: landing)
    }

    private func rsyncNow(files: [String], from: String, to: String, landing: (@MainActor () async -> Int64?)? = nil) async -> Copied {
        let list = staging.appendingPathComponent("list-\(UUID().uuidString).txt")
        try? FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: list.path, contents: Data(files.map { $0 + "\n" }.joined().utf8))
        defer { try? FileManager.default.removeItem(at: list) }
        let arguments = ["-az", "--stats", "--files-from=" + list.path] + box.rsyncOptions(false) + [from, to]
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
            let ok = [0, 24].contains(output.status)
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
