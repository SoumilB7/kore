import Foundation
import KoreCore
import LinkProtocol
import src

extension HostDaemon {
    var staging: URL { paths.state.appendingPathComponent("staging") }

    func sweepStaging() {
        let sides = HostSides(state: paths.state)
        for hc in chats + closedChats {
            guard let hold = hc.record.moving else { continue }
            if Self.inSwitch(hc, hold.moveId, sides) { continue }
            hc.setMoving(nil)
            HostJournal.note("move cleared at start", ["chat": hc.id, "move": hold.moveId])
        }
        var dirs = (try? FileManager.default.contentsOfDirectory(at: staging, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
        for kept in dirs where kept.lastPathComponent.hasSuffix("-ready-before") {
            let ready = kept.deletingLastPathComponent().appendingPathComponent(String(kept.lastPathComponent.dropLast("-before".count)))
            let moveId = String(ready.lastPathComponent.dropLast("-ready".count))
            if (chats + closedChats).contains(where: { $0.record.adoptedMove == moveId }) {
                SessionFiles.settle(ready)
            } else if (try? SessionFiles.restore(ready)) == nil {
                HostJournal.note("move restore failed", ["move": moveId])
                dirs.removeAll { $0 == kept }
            }
        }
        for dir in dirs {
            let made = (try? dir.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if Date().timeIntervalSince(made) > 86400 { try? FileManager.default.removeItem(at: dir) }
        }
    }

    static func spellings(_ folder: String) -> [String] {
        let real = SessionFiles.real(folder)
        return real == folder ? [folder] : [folder, real]
    }

    func sessionFiles(_ hc: HostChat, session: String) -> SessionFiles.Found {
        hc.record.provider == ProviderDescriptor.codex.id
            ? SessionFiles.codex(session, known: hc.record.transcript, env: sessionEnv)
            : SessionFiles.claude(session, folder: hc.record.folder, env: sessionEnv)
    }

    func sessionRoot(_ provider: String, folder: String) -> URL {
        provider == ProviderDescriptor.codex.id
            ? SessionFiles.codexSessions(sessionEnv)
            : SessionFiles.claudeProjects(sessionEnv).appendingPathComponent(ClaudeHistory.projectKey(for: URL(fileURLWithPath: folder)))
    }

    func release(_ args: ControlArgs, id: String, from client: LinkClient) async -> MoveResult {
        func refused(_ code: ResultCode, _ message: String) -> MoveResult { .refused(id, code, message) }
        guard let grant = client.holder, let phase = args.phase.flatMap(MovePhase.init(rawValue:)) else { return refused(.invalid, "Name the phase.") }
        guard let hc = args.chatId.flatMap(chat) else { return refused(.goneChat, "No such chat on this box.") }
        if phase != .abort, sides?.allows(Self.standard(hc.record.folder), move: args.moveId) == false { return refused(.moving, Self.wholeWindowLine) }
        if args.reclaim == true { return reclaim(hc, args, id: id, grant: grant) }
        switch phase {
        case .prepare:
            let again = args.moveId.flatMap { asked in hc.record.moving.map { $0.moveId == asked && $0.grant == grant } } ?? false
            if !again, let refusal = Self.chatHeld(hc) { return refused(refusal.code, refusal.message) }
            guard again || args.gen == hc.gen else { return refused(.staleGen, "The chat moved since; look again.") }
            guard let session = hc.record.session else { return refused(.goneSession, "Nothing to move yet: the chat hasn't started.") }
            if !hc.idle {
                guard args.stop == true else { return refused(.busy, "The chat is working.") }
                hc.chat?.stop()
            }
            let moveId = args.moveId ?? UUID().uuidString.lowercased()
            if !again, !hc.setMoving(MoveHold(moveId: moveId, grant: grant, at: Date().timeIntervalSince1970, name: args.host)) {
                return refused(.busy, "The box couldn't save the hold.")
            }
            sides?.touch(moveId)
            moveClients[moveId] = ObjectIdentifier(client)
            sleep(hc, final: true)
            let found = sessionFiles(hc, session: session)
            guard let first = found.files.first(where: { !$0.contains("/") || hc.record.provider == ProviderDescriptor.codex.id }) else {
                unfreeze(hc, evenUnsaved: true)
                return refused(.goneSession, "The CLI's session file isn't on this box.")
            }
            hc.setTranscript(found.root.appendingPathComponent(first).path)
            HostJournal.note("move prepare", ["chat": hc.id, "move": moveId, "grant": grant, "files": "\(found.files.count)"])
            broadcast(chats: [hc])
            let settings = hc.record
            var answer = MoveResult(
                id: id, ok: true, chatId: hc.id,
                move: MoveInfo(
                    moveId: moveId, chatId: hc.id, provider: settings.provider, sessionId: session, folders: Self.spellings(settings.folder),
                    root: found.root.path, files: found.files, gen: hc.gen, title: hc.title, modelId: settings.controls?.modelId ?? settings.modelId,
                    effort: settings.controls?.effort ?? settings.effort, mode: settings.mode))
            answer.move?.bytes = SessionFiles.bytes(found)
            guard let digests = await Task.detached(operation: { SessionFiles.digests(found) }).value else {
                unfreeze(hc, evenUnsaved: true)
                return refused(.busy, "The box couldn't read the session file.")
            }
            answer.move?.digests = Self.digestless.contains(hc.id) ? nil : digests
            answer.move?.settings = hc.settings
            answer.move?.rollbackAt = Self.rollbackPoint(settings.provider, session: session)
            return answer
        case .commit:
            if let moveId = args.moveId, var done = releasedMoves.first(where: { $0.moveId == moveId && $0.grant == grant })?.result {
                done.id = id
                return done
            }
            if hc.record.moving == nil, let owner = hc.record.owner, owner.host == grant, owner.move != nil, owner.move == args.moveId {
                return MoveResult(id: id, ok: true, chatId: hc.id, owner: owner)
            }
            guard let hold = hc.record.moving, hold.moveId == args.moveId, hold.grant == grant else { return refused(.staleGen, "That move isn't under way.") }
            var owner = ChatOwner(host: grant, gen: hc.gen + 1, since: Int64(Date().timeIntervalSince1970 * 1000), name: args.host, mirrored: 0)
            owner.move = hold.moveId
            guard hc.handOver(to: owner) else {
                unfreeze(hc, evenUnsaved: true)
                return refused(.busy, "The box couldn't save the hand-over, so the chat stays here.")
            }
            moveClients[hold.moveId] = nil
            HostJournal.note("move commit", ["chat": hc.id, "move": hold.moveId, "gen": "\(owner.gen)"])
            followersChanged(hc)
            broadcast(chats: [hc])
            let result = MoveResult(id: id, ok: true, chatId: hc.id, owner: owner)
            releasedMoves.append((hold.moveId, grant, result))
            if releasedMoves.count > 32 { releasedMoves.removeFirst(releasedMoves.count - 32) }
            return result
        case .abort:
            if let hold = hc.record.moving, hold.moveId == args.moveId, hold.grant == grant, !unfreeze(hc) {
                return refused(.busy, "The box couldn't save the release.")
            }
            return MoveResult(id: id, ok: true, chatId: hc.id)
        }
    }

    private func reclaim(_ hc: HostChat, _ args: ControlArgs, id: String, grant: String) -> MoveResult {
        func refused(_ code: ResultCode, _ message: String) -> MoveResult { .refused(id, code, message) }
        guard let moveId = args.moveId else { return refused(.invalid, "Name the move.") }
        if let owner = hc.record.owner, owner.onBox, owner.move == moveId { return MoveResult(id: id, ok: true, chatId: hc.id, owner: owner) }
        if let hold = hc.record.moving, hold.moveId == moveId, hold.grant == grant {
            guard unfreeze(hc) else { return refused(.busy, "The box couldn't save the release.") }
            return MoveResult(id: id, ok: true, chatId: hc.id, owner: hc.record.owner)
        }
        guard let owner = hc.record.owner, owner.host == grant, owner.move == moveId else { return MoveResult(id: id, ok: true, chatId: hc.id, owner: hc.record.owner) }
        var back = ChatOwner(host: ChatOwner.box, gen: owner.gen + 1, since: Int64(Date().timeIntervalSince1970 * 1000))
        back.move = moveId
        guard hc.setOwner(back) else { return refused(.busy, "The box couldn't save taking the chat back.") }
        releasedMoves.removeAll { $0.moveId == moveId }
        HostJournal.note("move reclaim", ["chat": hc.id, "move": moveId, "gen": "\(back.gen)"])
        followersChanged(hc)
        broadcast(chats: [hc])
        return MoveResult(id: id, ok: true, chatId: hc.id, owner: back)
    }

    static let wholeWindowLine = "This window switches as a whole: use the switch at the top left."

    @discardableResult
    func unfreeze(_ hc: HostChat, evenUnsaved: Bool = false) -> Bool {
        guard let hold = hc.record.moving else { return true }
        guard hc.setMoving(nil, evenUnsaved: evenUnsaved) || evenUnsaved else { return false }
        moveClients[hold.moveId] = nil
        defer { broadcast(chats: [hc]) }
        HostJournal.note("move abort", ["chat": hc.id, "move": hold.moveId])
        return true
    }

    static func inSwitch(_ hc: HostChat, _ moveId: String, _ sides: HostSides?) -> Bool {
        guard let side = sides?.side(of: standard(hc.record.folder))?.side else { return false }
        return [side.pending?.op, side.onBox ? nil : side.op].compactMap { $0 }.contains { moveId.hasPrefix($0 + "-") }
    }

    func movesEnded(_ client: LinkClient) {
        let mine = ObjectIdentifier(client)
        for (moveId, owner) in moveClients where owner == mine {
            moveClients[moveId] = nil
            let dir = staging.appendingPathComponent(moveId)
            if let hc = chats.first(where: { $0.record.moving?.moveId == moveId }) {
                if Self.inSwitch(hc, moveId, sides) { continue }
                unfreeze(hc)
                try? FileManager.default.removeItem(at: dir)
                continue
            }
            HostJournal.note("move kept", ["move": moveId, "for": "\(Int(stagingGrace))s"])
            DispatchQueue.main.asyncAfter(deadline: .now() + stagingGrace) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.moveClients[moveId] == nil else { return }
                    try? FileManager.default.removeItem(at: dir)
                }
            }
        }
    }

    func adoptReminder(_ hc: HostChat, _ reminder: LinkReminder?) {
        guard remindersArmed, reminder?.firedAt == nil, reminder != nil || hc.record.reminderGen != nil else { return hc.keepReminder(reminder) }
        _ = setReminder(hc, reminder)
    }

    func adopt(_ args: ControlArgs, id: String, from client: LinkClient) async -> MoveResult {
        let commit = args.phase == MovePhase.commit.rawValue
        if commit, let moveId = args.moveId, var done = adoptedMoves.first(where: { $0.moveId == moveId })?.result {
            done.id = id
            return done
        }
        let result = await adoptOnce(args, id: id, from: client)
        if commit, result.ok, let moveId = args.moveId {
            adoptedMoves.append((moveId, result))
            if adoptedMoves.count > 32 { adoptedMoves.removeFirst(adoptedMoves.count - 32) }
        }
        return result
    }

    private func adoptOnce(_ args: ControlArgs, id: String, from client: LinkClient) async -> MoveResult {
        func refused(_ code: ResultCode, _ message: String) -> MoveResult { .refused(id, code, message) }
        let (args, capped) = Self.boxCapped(args, fullAccess: client.mayFullAccess)
        guard let grant = client.holder, let phase = args.phase.flatMap(MovePhase.init(rawValue:)), let moveId = args.moveId,
            LinkMoves.plainMoveID(moveId)
        else { return refused(.invalid, "Name the move.") }
        let dir = staging.appendingPathComponent(moveId, isDirectory: true)
        func held() -> HostChat? {
            guard let hc = args.chatId.flatMap(chat), let owner = hc.record.owner, owner.host == grant, owner.gen == args.gen,
                hc.record.session == args.sessionId, hc.record.provider == args.provider
            else { return nil }
            return hc
        }
        sides?.touch(moveId)
        if phase != .abort, let folder = args.folder.map(Self.standard), sides?.allows(folder, move: moveId) == false {
            return refused(.moving, Self.wholeWindowLine)
        }
        switch phase {
        case .prepare:
            guard let session = args.sessionId, let provider = args.provider, Registry.provider(provider) != nil else { return refused(.invalid, "No such CLI.") }
            do {
                try? FileManager.default.removeItem(at: dir)
                try HostPaths.privateFolder(staging)
                try HostPaths.privateFolder(dir)
            } catch {
                return refused(.busy, "The box couldn't make its staging folder.")
            }
            moveClients[moveId] = ObjectIdentifier(client)
            var files: [String] = []
            let target = held()
            if let hc = target, let macFolder = args.from {
                let found = sessionFiles(hc, session: session)
                let rewrite = FolderRewrite(from: Self.spellings(hc.record.folder), to: macFolder)
                files = found.files
                _ = try? rewrite.files(found.files, from: found.root, to: dir)
            }
            return MoveResult(
                id: id, ok: true, chatId: target?.id,
                move: MoveInfo(
                    moveId: moveId, chatId: target?.id, provider: provider, sessionId: session, folders: [], root: dir.path, files: files,
                    gen: target?.gen ?? 0, fastForward: target != nil))
        case .commit:
            let ready = staging.appendingPathComponent(moveId + "-ready", isDirectory: true)
            if let done = (chats + closedChats).first(where: { $0.record.adoptedMove == moveId }) {
                SessionFiles.settle(ready)
                if let session = done.record.session { Self.keepSent(args.sent, session: session) }
                return MoveResult(id: id, ok: true, chatId: done.id, owner: done.record.owner, settings: Self.said(done))
            }
            guard let session = args.sessionId, let provider = args.provider, let folder = args.folder.map(Self.standard), serves(folder),
                !HostConfig.missing(folder)
            else { return refused(.goneFolder, "That folder isn't on this box.") }
            guard FileManager.default.fileExists(atPath: dir.path) else { return refused(.goneSession, "Nothing was staged for that move.") }
            let files = SessionFiles.tree(staging, under: moveId).map { String($0.dropFirst(moveId.count + 1)) }
            guard !files.isEmpty else { return refused(.goneSession, "Nothing was staged for that move.") }
            guard !movesPlacing.contains(moveId) else { return refused(.busy, "The box is still placing that session.") }
            let root = sessionRoot(provider, folder: folder)
            let fastForward = held()
            if fastForward == nil, let other = (chats + closedChats).first(where: { $0.record.session == session }),
                sessionFiles(other, session: session).files.isEmpty == false
            {
                try? FileManager.default.removeItem(at: dir)
                moveClients[moveId] = nil
                return refused(.staleGen, "\(other.title) moved on here meanwhile; this copy stays on the Mac.")
            }
            let rewrite = FolderRewrite(from: args.folders ?? (args.from.map { [$0] } ?? []), to: SessionFiles.real(folder))
            defer { try? FileManager.default.removeItem(at: ready) }
            movesPlacing.insert(moveId)
            let digests = args.digests
            let placing: (changed: Bool, failed: String?) = await Task.detached {
                if let digests, !SessionFiles.matches(dir, digests) { return (true, nil) }
                do {
                    try? FileManager.default.removeItem(at: ready)
                    _ = try rewrite.files(files, from: dir, to: ready)
                    guard SessionFiles.intact(ready, files, provider: provider) else { return (false, "The session's last row didn't copy whole · try again") }
                    try SessionFiles.replace(files, from: ready, into: root)
                    return (false, nil)
                } catch {
                    return (false, "The box couldn't place the session: \(error.localizedDescription)")
                }
            }.value
            movesPlacing.remove(moveId)
            if placing.changed { return refused(.busy, "The session changed while it copied · try again") }
            if let failed = placing.failed { return refused(.busy, failed) }
            let placed = { [self] in
                SessionFiles.settle(ready)
                try? FileManager.default.removeItem(at: dir)
                moveClients[moveId] = nil
            }
            let main = files.first { provider == ProviderDescriptor.codex.id || !$0.contains("/") }.map { root.appendingPathComponent($0).path }
            let owner = ChatOwner(host: ChatOwner.box, gen: (args.gen ?? 0) + 1, since: Int64(Date().timeIntervalSince1970 * 1000))
            Self.keepRollbackPoint(args.rollbackAt, provider: provider, session: session)
            if let hc = fastForward {
                let complete = hc.record.owner?.mirrored == args.seq && args.seq != nil
                let boxNewer = Self.boxNewer(boxAt: hc.record.settingsAt, since: hc.record.owner?.since, macChanged: args.settings?.changed)
                var notes = [capped].compactMap { $0 }
                if boxNewer {
                    hc.adopted(session: session, transcript: main, title: args.title, modelId: nil, effort: nil, mode: nil)
                } else {
                    hc.adopted(session: session, transcript: main, title: args.title, modelId: args.modelId, effort: args.level, mode: args.mode)
                    if let settings = args.settings {
                        hc.carry(settings.withoutDraft)
                        let login = carried(login: settings.login, provider: hc.record.provider, fallback: hc.record.account)
                        hc.setAccount(login.account, stamp: false)
                        let tier = carried(tier: settings.arsenal)
                        hc.arsenal = tier.tier
                        notes += [login.note, tier.note].compactMap { $0 }
                    }
                }
                if let draft = args.settings?.draft { hc.carry(ChatSettings(draft: draft)) }
                if let settings = args.settings { adoptReminder(hc, settings.reminder) }
                guard hc.setOwner(owner, adopted: moveId) else {
                    try? SessionFiles.restore(ready)
                    return refused(.busy, "The box couldn't save the handover.")
                }
                placed()
                Self.keepSent(args.sent, session: session)
                hc.forgetLog()
                if !complete { hc.stream.restart(with: []) }
                HostJournal.note(
                    "move adopt", ["chat": hc.id, "move": moveId, "gen": "\(owner.gen)", "mirrored": complete ? "all" : "some", "settings": boxNewer ? "box" : "mac"])
                followersChanged(hc)
                broadcast(chats: [hc])
                return MoveResult(
                    id: id, ok: true, message: notes.isEmpty ? nil : notes.joined(separator: " · "), chatId: hc.id, owner: owner,
                    settings: Self.said(hc))
            }
            guard
                let hc = newChat(
                    folder: folder, provider: provider, modelId: args.modelId, title: args.title, mode: args.mode, effort: args.level, session: session,
                    settings: args.settings, adopting: true, shape: { [from = args.host ?? grant] in (($0.from, $0.transcript, $0.adoptedMove) = (from, main, moveId)) })
            else {
                try? SessionFiles.restore(ready)
                return refused(.invalid, "The box couldn't make the chat.")
            }
            placed()
            Self.keepSent(args.sent, session: session)
            HostJournal.note("move adopt", ["chat": hc.id, "move": moveId, "new": "true"])
            broadcast(chats: [hc])
            return MoveResult(id: id, ok: true, message: Self.joined(capped, hc.carriedNote), chatId: hc.id, owner: nil, settings: Self.said(hc))
        case .abort:
            moveClients[moveId] = nil
            try? FileManager.default.removeItem(at: dir)
            return MoveResult(id: id, ok: true)
        }
    }

    static func rollbackPoint(_ provider: String, session: String) -> String? {
        provider == ProviderDescriptor.claude.id ? LinkMoves.rollbackPoint(RollbackPoints.at(session)) : nil
    }

    static func keepRollbackPoint(_ at: String?, provider: String, session: String) {
        guard provider == ProviderDescriptor.claude.id else { return }
        if let at = LinkMoves.rollbackPoint(at) { RollbackPoints.set(at, for: session) } else { RollbackPoints.forget(session) }
    }

    func mirror(_ args: ControlArgs, id: String, from client: LinkClient) -> MoveResult {
        guard let hc = args.chatId.flatMap(chat) else { return .refused(id, .goneChat, "No such chat on this box.") }
        guard var owner = hc.record.owner, !owner.onBox, owner.host == client.holder, owner.gen == args.gen else {
            return .refused(id, .staleGen, "This Mac doesn't hold that chat.")
        }
        var have = owner.mirrored ?? 0
        let start = args.seq ?? 0
        guard start <= have else { return MoveResult(id: id, ok: false, code: .invalid, message: "Send from \(have).", mirrored: have) }
        for (offset, item) in (args.events?.items ?? []).enumerated() where start + offset == have {
            if let event = item.e { hc.stream.add(event, by: nil) }
            have += 1
        }
        if have != owner.mirrored {
            owner.mirrored = have
            hc.setOwner(owner)
        }
        return MoveResult(id: id, ok: true, mirrored: have)
    }

    func followersChanged(_ hc: HostChat) {
        let now = hc.isReplica && provenClients.contains { $0.streams(hc.id) || $0.follows(hc.id) }
        guard now != hc.followedByOthers else { return }
        hc.followedByOthers = now
        broadcast(chats: [hc])
    }

    nonisolated static func boxNewer(boxAt: Int64?, since: Int64?, macChanged: Bool?) -> Bool {
        guard let boxAt, boxAt > (since ?? 0) else { return false }
        return macChanged == false
    }

    static func boxCapped(_ args: ControlArgs, fullAccess: Bool = false) -> (ControlArgs, String?) {
        guard let provider = args.provider else { return (args, nil) }
        var args = args
        var line: String?
        func capped(_ mode: String) -> (mode: String, line: String)? {
            if let root = rootRefusal(provider, mode) { return (LinkPolicy.cappedMode(mode, provider: provider), root) }
            let capped = LinkPolicy.cappedMode(mode, provider: provider, fullAccess: fullAccess)
            return capped == mode ? nil : (capped, LinkPolicy.boxCappedLine(provider, to: capped))
        }
        if let mode = args.mode, let to = capped(mode) {
            args.mode = to.mode
            line = to.line
        }
        if let mode = args.settings?.mode, let to = capped(mode) {
            args.settings?.mode = to.mode
            line = to.line
        }
        return (args, line)
    }

    static var digestless: Set<String> = []

    // claude refuses bypass-permission flags when run as root unless IS_SANDBOX is set.
    nonisolated(unsafe) static var bypassRefusedAsRoot = ClaudeSession.bypassRefusedAsRoot

    static func rootRefusal(_ provider: String?, _ mode: String?) -> String? {
        guard bypassRefusedAsRoot, provider == "claude", mode == ClaudeModes.fullAccess else { return nil }
        return LinkPolicy.boxRootLine(ProcessInfo.processInfo.hostName.split(separator: ".").first.map(String.init) ?? "this box")
    }

    static func joined(_ lines: String?...) -> String? {
        let said = lines.compactMap { $0 }
        return said.isEmpty ? nil : said.joined(separator: " · ")
    }

    static func said(_ hc: HostChat) -> ChatSettings {
        var settings = hc.settings.withoutDraft
        settings.at = nil
        settings.changed = nil
        return settings
    }
}
