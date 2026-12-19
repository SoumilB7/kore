import Foundation
import KoreCore
import LinkProtocol
import src

extension HostConnection {
    var copiesChats: Bool { caps.contains("chatCopy") }
    package var takesFullAccess: Bool { control == .full && caps.contains(LinkPolicy.fullAccessCap) }
}

@MainActor
package enum CopyEnd {
    case mac(String)
    case box(ChatMoves, folder: String)

    package var folder: String {
        switch self {
        case .mac(let folder): folder
        case .box(_, let folder): folder
        }
    }
}

@MainActor
package struct CopySource {
    package var end: CopyEnd
    package var id: String
    package var provider: String
    package var title: String
    package var known: String?
    package var settings: ChatSettings?

    package init(end: CopyEnd, id: String, provider: String, title: String, known: String? = nil, settings: ChatSettings? = nil) {
        self.end = end
        self.id = id
        self.provider = provider
        self.title = title
        self.known = known
        self.settings = settings
    }
}

package struct ChatCopy: Sendable, Equatable {
    package var provider: String
    package var session: String
    package var chatId: String?
    package var title: String?
    package var settings = ChatSettings()
    package var whole = true
    package var notes: [String] = []
    package var cost = MoveCost()

    package var modelId: String? { settings.modelId }
    package var effort: String? { settings.effort }
    package var mode: String? { settings.mode }
}

extension ChatSettings {
    @MainActor package func said(to connection: HostConnection, provider: String, arsenal allowed: Bool = true, notes: inout [String]) -> ChatSettings {
        var said = self
        if let cli = connection.clis.first(where: { $0.provider == provider }) {
            let models = cli.models.map {
                ModelOption(id: $0.id, name: $0.name, resolved: $0.id, efforts: $0.efforts, supportsAutoMode: $0.auto, supportsFastMode: $0.fast)
            }
            let fitted = CarriedControls.fitted(model: modelId, effort: effort, among: models, place: "on \(NodeNames.name(connection.alias))")
            (said.modelId, said.effort) = (fitted.model, fitted.effort)
            notes += fitted.notes
        }
        if let mode, case let capped = LinkPolicy.cappedMode(mode, provider: provider, fullAccess: connection.takesFullAccess), capped != mode {
            said.mode = capped
            notes.append(LinkPolicy.boxCappedLine(provider, to: capped))
        }
        said.arsenal = allowed ? BoxTools.said(arsenal, caps: connection.caps) : nil
        if let asked = arsenal, said.arsenal != asked {
            notes.append(
                allowed
                    ? "Arsenal \(Self.tierName(asked)) isn't on \(NodeNames.name(connection.alias)) · \(said.arsenal.map(Self.tierName) ?? "off")"
                    : "Arsenal \(Self.tierName(asked)) is off · chats can't use Arsenal here")
        }
        return said
    }
}

extension ChatSettings {
    func asked(provider: String) -> ChatSettings {
        var said = self
        said.mode = LinkPolicy.askedMode(mode, provider: provider)
        said.modeCeiling = min(modeCeiling ?? .max, LinkPolicy.leavePlanMaxLevel.rawValue)
        said.arsenal = nil
        said.planAllow = false
        return said
    }
}

@MainActor
package struct ChatCopies {
    package var env: [String: String]
    package var staging: URL
    package var trash: URL
    package var progress: (@MainActor (_ bytes: Int64, _ total: Int64) -> Void)?
    package var stopper: Spawn?
    package var noted: (@MainActor (String?) -> Void)?
    package var arsenalAllowed = true
    package var asked = false
    package var phone: UUID?
    package var patience: Duration = .seconds(60)

    package init(env: [String: String] = ProcessInfo.processInfo.environment, staging: URL, trash: URL) {
        self.env = env
        self.staging = staging
        self.trash = trash
    }

    func told(_ args: ControlArgs) -> ControlArgs {
        var args = args
        args.phone = phone?.uuidString.lowercased()
        return args
    }

    func unchecked(_ connection: HostConnection) -> MoveFailure? {
        phone == nil || connection.caps.contains(LinkPolicy.copyForCap) ? nil : MoveFailure("Update kore-host on \(NodeNames.name(connection.alias)) to copy from a phone")
    }

    func back(_ connection: HostConnection) async -> Bool {
        let end = ContinuousClock.now + patience
        while !connection.isOnline {
            if case .refused = connection.phase { return false }
            guard connection.inUse, stopper?.isStopped != true, ContinuousClock.now < end else { return false }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return true
    }

    func commit(_ args: ControlArgs, on connection: HostConnection) async -> MoveResult {
        let box = NodeNames.name(connection.alias)
        let nothing = "Lost \(box) partway · nothing changed"
        let unsure = "Lost \(box) at the end · look there before copying again"
        guard await back(connection) else { return .refused("", .unknown, nothing) }
        var said = await connection.move(.chatAdoptCopy, args)
        if !said.ok, said.message == connection.lostLine {
            guard await back(connection) else { return .refused("", .unknown, unsure) }
            said = await connection.move(.chatAdoptCopy, args)
            if !said.ok, said.message == connection.lostLine { return .refused("", .unknown, unsure) }
        }
        return !said.ok && said.code == .goneSession ? .refused(said.id, .goneSession, nothing) : said
    }

    static func rollbackPoint(_ provider: String, _ at: String?) -> String? {
        provider == ProviderDescriptor.claude.id ? LinkMoves.rollbackPoint(at) : nil
    }

    static func keepRollbackPoint(_ at: String?, provider: String, session: String) {
        guard let at = rollbackPoint(provider, at) else { return }
        RollbackPoints.set(at, for: session)
    }

    func metered(_ moves: ChatMoves, base: Int64, total: Int64) -> ChatMoves {
        var moves = moves
        moves.stopper = stopper
        moves.noted = noted
        if let progress { moves.progress = { bytes, _ in progress(min(base + bytes, total), total) } }
        return moves
    }

    package func copy(
        _ source: CopySource, to target: CopyEnd, as new: String = SessionCopy.newId(), title: String? = nil, line: String? = nil, stop: Bool = false,
        whole: Bool = false, draft: Bool = false
    ) async -> Result<ChatCopy, MoveFailure> {
        let title = title ?? source.title
        func carried(_ settings: ChatSettings?, _ provider: String) -> ChatSettings {
            var settings = settings?.linkable ?? ChatSettings()
            if asked { settings = settings.asked(provider: provider) }
            if !draft { settings = settings.asCopy }
            settings.at = nil
            settings.changed = nil
            return settings
        }
        switch source.end {
        case .mac(let from):
            let found = SessionCopy.files(provider: source.provider, session: source.id, folder: from, known: source.known, env: env)
            guard !found.files.isEmpty else { return .failure(MoveFailure("The chat's session isn't on this Mac")) }
            let cut = Self.rollbackPoint(source.provider, RollbackPoints.at(source.id))
            let total = SessionFiles.bytes(found)
            progress?(0, total)
            switch target {
            case .mac(let to):
                let (env, provider, old) = (env, source.provider, source.id)
                let settings = carried(source.settings, source.provider)
                ModeCeilings.put(settings.modeCeiling, for: new)
                let placed = await Task.detached(priority: .userInitiated) { () -> Result<SessionFiles.Found, MoveFailure> in
                    do {
                        return .success(
                            try SessionCopy.placed(
                                found, provider: provider, folders: SessionCopy.spellings(from), session: old, to: to, as: new, whole: whole, env: env))
                    } catch {
                        return .failure(MoveFailure(Self.line(error)))
                    }
                }.value
                if case .success = placed {
                    progress?(total, total)
                    Self.keepRollbackPoint(cut, provider: provider, session: new)
                } else {
                    ModeCeilings.put(nil, for: new)
                }
                return placed.map { _ in ChatCopy(provider: provider, session: new, title: title, settings: settings) }
            case .box(let moves, let folder):
                return await push(
                    found, provider: source.provider, old: source.id, folders: SessionCopy.spellings(from), to: metered(moves, base: 0, total: total), folder: folder, as: new,
                    settings: ChatCopy(provider: source.provider, session: new, title: title, settings: carried(source.settings, source.provider)), line: line, rollbackAt: cut)
            }
        case .box(let moves, let folder):
            guard moves.connection.copiesChats else { return .failure(MoveFailure("Update kore-host on \(NodeNames.name(moves.connection.alias)) to copy chats")) }
            if let failure = unchecked(moves.connection) { return .failure(failure) }
            if case .box(let other, _) = target, let failure = unchecked(other.connection) { return .failure(failure) }
            var cost = MoveCost()
            let said = await moves.connection.move(
                .chatCopy,
                told(ControlArgs(title: source.title, sourceId: source.id, provider: source.provider, folder: folder, phase: MovePhase.prepare.rawValue, stop: stop ? true : nil)))
            cost.linkBytes += moves.connection.lastMoveBytes
            guard said.ok, let info = said.move else { return .failure(MoveFailure(said.message ?? "Couldn't copy it", said.code)) }
            let files = info.files.filter(SessionFiles.plain)
            guard !files.isEmpty else { return .failure(MoveFailure("Nothing to copy")) }
            let stage = staging.appendingPathComponent(LinkMoves.plainMoveID(info.moveId) ? info.moveId : UUID().uuidString, isDirectory: true)
            try? FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: stage) }
            let size = info.bytes ?? 0
            let total: Int64 = if case .box = target { size * 2 } else { size }
            progress?(0, total)
            let pulled = await metered(moves, base: 0, total: total).rsync(
                files: files, from: moves.box.spec(info.root + "/"), to: stage.path + "/", landing: ChatMoves.bytes(stage))
            cost.rsyncReceived += pulled.received
            cost.rsyncSent += pulled.sent
            guard pulled.ok else { return .failure(MoveFailure("Couldn't copy the session: \(pulled.said)")) }
            let found = SessionFiles.Found(root: stage, files: files)
            let settings = carried(info.settings ?? ChatSettings(modelId: info.modelId, effort: info.effort, mode: info.mode), info.provider)
            var made = ChatCopy(provider: info.provider, session: new, title: title, settings: settings, whole: info.settings != nil, cost: cost)
            switch target {
            case .mac(let to):
                let (env, old, folders) = (env, info.sessionId, info.folders)
                ModeCeilings.put(settings.modeCeiling, for: new)
                let placed = await Task.detached(priority: .userInitiated) { () -> Result<SessionFiles.Found, MoveFailure> in
                    do {
                        return .success(try SessionCopy.placed(found, provider: info.provider, folders: folders, session: old, to: to, as: new, whole: whole, env: env))
                    } catch {
                        return .failure(MoveFailure(Self.line(error)))
                    }
                }.value
                made.cost.files = files.count
                if case .success = placed {
                    progress?(total, total)
                    Self.keepRollbackPoint(info.rollbackAt, provider: info.provider, session: new)
                } else {
                    ModeCeilings.put(nil, for: new)
                }
                return placed.map { _ in made }
            case .box(let other, let folder):
                return await push(
                    found, provider: info.provider, old: info.sessionId, folders: info.folders, to: metered(other, base: size, total: total), folder: folder, as: new,
                    settings: made, line: line, rollbackAt: Self.rollbackPoint(info.provider, info.rollbackAt))
            }
        }
    }

    func push(
        _ found: SessionFiles.Found, provider: String, old: String, folders: [String], to moves: ChatMoves, folder: String, as new: String,
        settings: ChatCopy, line: String?, rollbackAt: String? = nil
    ) async -> Result<ChatCopy, MoveFailure> {
        let connection = moves.connection
        guard connection.copiesChats else { return .failure(MoveFailure("Update kore-host on \(NodeNames.name(connection.alias)) to copy chats")) }
        if let failure = unchecked(connection) { return .failure(failure) }
        var made = settings
        if let there = Self.landed(new, on: connection) { return .success(there.with(made)) }
        let moveId = UUID().uuidString.lowercased()
        let prepared = await connection.move(
            .chatAdoptCopy, told(ControlArgs(provider: provider, sessionId: new, phase: MovePhase.prepare.rawValue, moveId: moveId)), resend: true)
        made.cost.linkBytes += connection.lastMoveBytes
        guard prepared.ok, let info = prepared.move else { return .failure(MoveFailure(prepared.message ?? "Couldn't copy it there", prepared.code)) }
        func abort(_ line: String) -> Result<ChatCopy, MoveFailure> {
            if connection.isOnline { Task { _ = await connection.move(.chatAdoptCopy, ControlArgs(phase: MovePhase.abort.rawValue, moveId: moveId)) } }
            return .failure(MoveFailure(line))
        }
        let pushed = await moves.rsync(files: found.files, from: found.root.path + "/", to: moves.box.spec(info.root + "/"))
        made.cost.rsyncSent += pushed.sent
        made.cost.rsyncReceived += pushed.received
        made.cost.files = found.files.count
        guard pushed.ok else { return abort("Couldn't copy the session: \(pushed.said)") }
        made.settings = settings.settings.said(to: connection, provider: provider, arsenal: arsenalAllowed, notes: &made.notes).linkable
        var commit = ControlArgs(
            title: settings.title.map { String($0.prefix(LinkPolicy.maxTitle)) }, modelId: made.settings.modelId, level: made.settings.effort, sourceId: old,
            provider: provider, sessionId: new, mode: made.settings.mode, folder: folder, folders: folders, phase: MovePhase.commit.rawValue, moveId: moveId,
            copiedFrom: line, settings: made.settings)
        commit.rollbackAt = rollbackAt
        let adopted = await self.commit(told(commit), on: connection)
        made.cost.linkBytes += connection.lastMoveBytes
        if !adopted.ok, adopted.code == .staleGen, let there = Self.landed(new, on: connection) { return .success(there.with(made)) }
        guard adopted.ok, let chatId = adopted.chatId else { return .failure(MoveFailure(adopted.message ?? "\(NodeNames.name(connection.alias)) didn't take it", adopted.code)) }
        made.chatId = chatId
        if let note = adopted.message { made.notes.append(note) }
        if let landed = adopted.settings?.linkable { made.settings = landed }
        HostLog.event(connection.alias, "copy there", ["chat": chatId, "files": String(found.files.count), "bytes": String(made.cost.rsyncSent)])
        return .success(made)
    }

    static func landed(_ session: String, on connection: HostConnection) -> ChatMeta? { connection.chats.values.first { $0.sessionId == session } }

    package func cut(_ source: CopySource, to target: CopyEnd, as new: String = SessionCopy.newId()) async -> (copy: Result<ChatCopy, MoveFailure>, kept: MoveFailure?) {
        let made = await copy(source, to: target, as: new, stop: true, whole: true, draft: true)
        guard case .success = made else { return (made, nil) }
        if case .failure(let failure) = await removeSource(source) { return (made, failure) }
        return (made, nil)
    }

    package func removeSource(_ source: CopySource) async -> Result<Void, MoveFailure> {
        switch source.end {
        case .mac(let folder):
            let found = SessionCopy.files(provider: source.provider, session: source.id, folder: folder, known: source.known, env: env)
            guard !found.files.isEmpty else { return .success(()) }
            do {
                try SessionCopy.trash(found, session: source.id, into: trash)
                return .success(())
            } catch {
                return .failure(MoveFailure("The copy is made; the original stays: \(Self.line(error))"))
            }
        case .box(let moves, let folder):
            let said = await moves.connection.move(
                .chatCopy, ControlArgs(sourceId: source.id, provider: source.provider, folder: folder, phase: MovePhase.commit.rawValue))
            return said.ok ? .success(()) : .failure(MoveFailure("The copy is made; the original stays on \(NodeNames.name(moves.connection.alias))", said.code))
        }
    }

    nonisolated static func line(_ error: any Error) -> String {
        if let copy = error as? SessionCopy.CopyError { return copy.line }
        return "Couldn't copy the session: \(error.localizedDescription)"
    }
}

extension ChatMeta {
    func with(_ copy: ChatCopy) -> ChatCopy {
        var copy = copy
        copy.chatId = id
        return copy
    }
}
