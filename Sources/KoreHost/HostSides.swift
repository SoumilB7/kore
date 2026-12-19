import Foundation
import KoreCore
import LinkProtocol
import src

@MainActor
final class HostSides {
    static let pendingLimit: Int64 = 30 * 60 * 1000
    static var wait: (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    static let unreadableLine = "The box couldn't read its switch record"
    private(set) var all: [String: WindowSide] = [:]
    private(set) var unreadable: String?
    private(set) var blocked: Set<String> = []
    private var kept = Kept()
    var exiting: [String: [Chat]] = [:]
    var sweep: (() -> Void)?
    private let url: URL
    private let keptURL: URL
    var write: (Data, URL) throws -> Void = { try HostPaths.privateFile($0, to: $1) }

    struct Kept: Codable {
        var touched: [String: Int64] = [:]
        var resumes: [String: [String]] = [:]
    }

    struct Unreadable: Error {}

    init(state: URL) {
        url = state.appendingPathComponent("sides.json")
        keptURL = state.appendingPathComponent("sides-kept.json")
        if FileManager.default.fileExists(atPath: url.path) {
            do {
                all = try JSONDecoder().decode([String: WindowSide].self, from: Data(contentsOf: url))
            } catch {
                unreadable = String(describing: error)
                HostJournal.note("side record unreadable", ["path": url.path, "error": String(describing: error).prefix(300).description], level: .error)
            }
        }
        if let data = try? Data(contentsOf: keptURL), let read = try? JSONDecoder().decode(Kept.self, from: data) { kept = read }
    }

    private func keep() {
        let ops = Set(all.values.flatMap { [$0.pending?.op, $0.op].compactMap(\.self) })
        kept.touched = kept.touched.filter { ops.contains($0.key) }
        kept.resumes = kept.resumes.filter { ops.contains($0.key) }
        if let data = try? JSONEncoder().encode(kept) { try? write(data, keptURL) }
    }

    func resumes(_ op: String, _ chats: [String]) {
        kept.resumes[op] = chats
        keep()
    }

    func resumed(_ op: String, _ chat: String) -> Bool { kept.resumes[op]?.contains(chat) == true }

    func swept(_ sweep: @escaping () -> Void) -> HostSides {
        self.sweep = sweep
        return self
    }

    func block(_ op: String, _ on: Bool) {
        if on { blocked.insert(op) } else { blocked.remove(op) }
    }

    func side(of folder: String) -> (root: String, side: WindowSide)? {
        all.filter { SyncPaths.within(folder, $0.key) }.max { $0.key.count < $1.key.count }.map { ($0.key, $0.value) }
    }

    func put(_ folder: String, _ side: WindowSide) throws {
        guard unreadable == nil else { throw Unreadable() }
        var next = all
        next[folder] = side
        try write(try JSONEncoder().encode(next), url)
        all = next
    }

    func touch(_ moveId: String, at now: Int64 = HostSides.now()) {
        guard let op = all.values.compactMap(\.pending?.op).first(where: { moveId.hasPrefix($0) }) else { return }
        kept.touched[op] = now
        keep()
    }

    func stale(at now: Int64 = HostSides.now()) -> [(folder: String, side: WindowSide)] {
        all.compactMap { folder, side in
            guard let pending = side.pending, now - max(pending.at, kept.touched[pending.op] ?? 0) > Self.pendingLimit else { return nil }
            return (folder, side)
        }
    }

    static func now() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    private var sweeping = false

    func refusal(_ folder: String) -> (code: ResultCode, message: String)? {
        if !sweeping, let sweep {
            sweeping = true
            sweep()
            sweeping = false
        }
        return held(folder)
    }

    func held(_ folder: String) -> (code: ResultCode, message: String)? {
        if unreadable != nil { return (.busy, Self.unreadableLine) }
        guard let side = side(of: folder)?.side else { return nil }
        if let pending = side.pending {
            let there = pending.to == WindowSide.box ? "this box" : pending.name ?? "the Mac"
            if blocked.contains(pending.op) { return (.moving, "The switch to \(there) stopped partway · finish or undo it from the Mac") }
            return (.moving, "Switching to \(there)")
        }
        if !side.onBox { return (.elsewhere, "On \(side.name ?? "the Mac") · switch the window to run it here") }
        return nil
    }

    func allows(_ folder: String, move moveId: String?) -> Bool {
        if unreadable != nil { return false }
        guard let side = side(of: folder)?.side else { return true }
        guard let op = side.pending?.op ?? side.op, let moveId else { return false }
        return moveId.hasPrefix(op + "-")
    }

    func rehome(_ grant: String, to id: String) throws {
        for (folder, side) in all where side.host == grant || side.pending?.by == grant {
            var next = side
            if next.host == grant { next.host = id }
            if next.pending?.by == grant { next.pending?.by = id }
            try put(folder, next)
        }
    }

    func reset(_ folder: String) throws -> WindowSide? {
        guard let found = side(of: folder) else { return nil }
        let next = WindowSide(host: WindowSide.box, gen: found.side.gen + 1)
        try put(found.root, next)
        return next
    }

    func home(where gone: (String) -> Bool) throws -> [String] {
        var moved: [String] = []
        for (folder, side) in all where (!side.onBox && gone(side.host)) || side.pending?.by.map(gone) == true {
            try put(folder, WindowSide(host: WindowSide.box, gen: side.gen + 1))
            moved.append(folder)
        }
        return moved
    }
}

enum SyncPaths {
    static func within(_ path: String, _ folder: String) -> Bool {
        let folder = folder.hasSuffix("/") ? String(folder.dropLast()) : folder
        return path == folder || path.hasPrefix(folder + "/")
    }
}

extension HostDaemon {
    static func held(_ hc: HostChat) -> (code: ResultCode, message: String)? {
        chatHeld(hc) ?? hc.sidesOf()?.refusal(standard(hc.record.folder))
    }

    var sides: HostSides? {
        get { services.sides }
        set {
            services.sides = newValue
            terminals.sides = newValue
        }
    }

    package static func keepSenders(_ paths: HostPaths) {
        let records = paths.state.appendingPathComponent("arsenal-messages", isDirectory: true)
        try? HostPaths.privateFolder(records)
        ArsenalRecords.root.value = records
    }

    static func keepSent(_ sent: ArsenalRecord.Message?, session: String) {
        guard let sent else { return }
        var record = ArsenalRecords.read(session) ?? ArsenalRecord()
        guard !record.messages.contains(where: { $0.ids == sent.ids }) else { return }
        record.messages.append(sent)
        ArsenalRecords.write(record, key: session)
    }

    static func continuing(_ hc: HostChat, id: String, text: String) -> Bool {
        guard let sides = hc.sidesOf(), let side = sides.side(of: standard(hc.record.folder))?.side, side.onBox, side.pending == nil,
            let op = side.op, id.hasPrefix(op + "-")
        else { return false }
        return hc.record.adoptedMove == id || sides.resumed(op, hc.id)
    }

    static func chatHeld(_ hc: HostChat) -> (code: ResultCode, message: String)? {
        if let moving = hc.record.moving { return (.moving, "Moving to \(moving.name ?? "another device")") }
        if hc.isReplica, let owner = hc.record.owner { return (.elsewhere, "On \(owner.name ?? owner.host) · read-only here") }
        return nil
    }

    func side(_ args: ControlArgs, id: String, from client: LinkClient?) async -> MoveResult {
        func refused(_ code: ResultCode, _ message: String) -> MoveResult { .refused(id, code, message) }
        guard let sides, let grant = client?.holder, let phase = args.phase.flatMap(SidePhase.init(rawValue:)),
            let asked = args.folder.map(HostDaemon.standard)
        else { return refused(.invalid, "Name the phase and the folder.") }
        guard client?.isPhone != true else { return refused(.invalid, "Only a Mac switches a window.") }
        if sides.unreadable != nil { return refused(.busy, HostSides.unreadableLine) }
        let known = sides.side(of: asked)
        let folder = known?.root ?? asked
        var side = known?.side ?? WindowSide()
        let inside = { [unowned self] in self.chats.filter { SyncPaths.within(HostDaemon.standard($0.record.folder), folder) } }
        func answer(_ side: WindowSide) -> MoveResult {
            var result = MoveResult(id: id, ok: true)
            result.side = side
            result.chats = inside().map(\.id)
            result.free = HostFiles.freeBytes(folder)
            if phase == .get {
                result.sessionBytes = inside().reduce(Int64(0)) { sum, hc in sum + (hc.record.session.map { SessionFiles.bytes(sessionFiles(hc, session: $0)) } ?? 0) }
                result.stateFree = HostFiles.freeBytes(paths.state.path)
            }
            return result
        }
        func save(_ next: WindowSide, _ what: String) -> MoveResult? {
            do {
                try sides.put(folder, next)
            } catch {
                return refused(.busy, "The box couldn't save the switch: \(error.localizedDescription)")
            }
            HostJournal.note("side " + what, ["folder": folder, "op": args.moveId, "gen": "\(next.gen)", "host": next.host])
            broadcast(chats: inside())
            return nil
        }
        func stopped(_ side: WindowSide) async -> MoveResult? {
            guard await stopAll(in: folder) else { return refused(.busy, Self.unstoppedLine) }
            guard side.pending?.stopped != true, var next = sides.side(of: folder)?.side, next.pending?.op == side.pending?.op else { return nil }
            next.pending?.stopped = true
            return save(next, "stopped")
        }
        switch phase {
        case .get:
            if known == nil, args.host != nil, let failed = save(WindowSide(name: args.host), "pair") { return failed }
            return answer(side)
        case .prepare:
            guard let op = args.moveId, let to = args.side else { return refused(.invalid, "Name the switch.") }
            sides.touch(op)
            if let pending = side.pending, pending.op == op {
                guard pending.by == grant else { return refused(.busy, "Another Mac is switching this window.") }
                return await stopped(side) ?? answer(side)
            }
            guard side.pending == nil else { return refused(.busy, "Another switch is under way.") }
            guard args.gen == side.gen else { return refused(.staleGen, "The window switched since; look again.") }
            let target = to == WindowSide.box ? WindowSide.box : grant
            guard side.onBox || side.host == grant else { return refused(.elsewhere, "On \(side.name ?? "another Mac") · switch it there") }
            let running = inside().filter { hc in hc.chat.map { $0.isWorking || !$0.approvals.pending.isEmpty } ?? false }.map(\.id)
            var pending = WindowSide.Pending(
                op: op, to: target, name: args.host ?? side.name, at: Int64(Date().timeIntervalSince1970 * 1000), interrupted: running)
            pending.by = grant
            pending.asked = inside().filter { hc in hc.chat.map { !$0.approvals.pending.isEmpty } ?? false }.map(\.id)
            side.pending = pending
            if let failed = save(side, "prepare") { return failed }
            sides.touch(op)
            return await stopped(side) ?? answer(sides.side(of: folder)?.side ?? side)
        case .commit:
            guard let op = args.moveId else { return refused(.invalid, "Name the switch.") }
            if side.op == op, side.pending == nil { return answer(side) }
            guard let pending = side.pending, pending.op == op else { return refused(.staleGen, "That switch isn't under way.") }
            guard pending.by == grant else { return refused(.busy, "Another Mac is switching this window.") }
            guard pending.stopped == true else { return refused(.busy, "The box is still stopping this window.") }
            if pending.to != WindowSide.box {
                let left = inside().filter { $0.record.session != nil && !Self.released($0, by: grant, in: op, listed: args.released ?? []) }
                guard left.isEmpty else { return refused(.busy, "\(left.count) chat(s) in this window haven't moved to the Mac yet.") }
            }
            let next = WindowSide(host: pending.to, name: pending.name, gen: side.gen + 1, op: op)
            if let failed = save(next, "commit") { return failed }
            if pending.to == WindowSide.box { sides.resumes(op, pending.interrupted ?? []) }
            sides.block(op, false)
            return answer(next)
        case .abort:
            guard let op = args.moveId else { return answer(side) }
            if let pending = side.pending, pending.op == op, pending.by != grant { return refused(.busy, "Another Mac is switching this window.") }
            let holds = inside().filter { hc in hc.record.moving.map { $0.grant == grant && $0.moveId.hasPrefix(op) } ?? false }
            guard holds.allSatisfy({ unfreeze($0) }) else {
                return refused(.busy, "The box couldn't save the release.")
            }
            guard side.pending?.op == op else { return answer(side) }
            side.pending = nil
            if let failed = save(side, "abort") { return failed }
            sides.block(op, false)
            return answer(side)
        }

    }

    static func released(_ hc: HostChat, by grant: String, in op: String, listed: [String]) -> Bool {
        guard listed.contains(hc.id) else { return false }
        if let hold = hc.record.moving { return hold.grant == grant && hold.moveId.hasPrefix(op + "-") }
        guard let owner = hc.record.owner else { return false }
        return owner.host == grant && owner.move?.hasPrefix(op + "-") == true
    }

    static let unstoppedLine = "Something in this window didn't stop on the box; try again."

    func expireSides(at now: Int64 = HostSides.now()) {
        guard let sides else { return }
        for (folder, side) in sides.stale(at: now) {
            guard let op = side.pending?.op else { continue }
            let inside = chats.filter { SyncPaths.within(HostDaemon.standard($0.record.folder), folder) }
            if inside.contains(where: { $0.isReplica && $0.record.owner?.move?.hasPrefix(op + "-") == true }) {
                if !sides.blocked.contains(op) {
                    sides.block(op, true)
                    HostJournal.note("side expiry blocked", ["folder": folder, "op": op], level: .error)
                    broadcast(chats: inside)
                }
                continue
            }
            guard inside.allSatisfy({ $0.record.moving?.moveId.hasPrefix(op) != true || unfreeze($0) }) else { continue }
            var next = side
            next.pending = nil
            guard (try? sides.put(folder, next)) != nil else { continue }
            HostJournal.note("side expired", ["folder": folder, "op": op])
            broadcast(chats: inside)
        }
    }

    func stopAll(in folder: String, within limit: Duration = .seconds(20)) async -> Bool {
        let held = chats.filter { SyncPaths.within(HostDaemon.standard($0.record.folder), folder) }
        let clis = held.compactMap(\.chat) + (sides?.exiting[folder] ?? [])
        for hc in held {
            heldWakes.removeValue(forKey: hc.id)?.cancel()
            hc.chat?.stop()
            sleep(hc, final: true)
        }
        let shells = terminals.stop(in: folder)
        let ttys = terminals
        let ended = AsyncStream<Bool> { done in
            Task { @MainActor in
                for chat in clis { await chat.exited() }
                for pty in shells { await ttys.ended(pty) }
                done.yield(true)
            }
            Task { @MainActor in
                await HostSides.wait(limit)
                done.yield(false)
            }
        }
        var stopped = false
        for await ok in ended {
            stopped = ok
            break
        }
        sides?.exiting[folder] = stopped ? nil : clis
        HostJournal.note("side stopped", ["folder": folder, "chats": "\(clis.count)", "shells": "\(shells.count)", "all": stopped ? "yes" : "no"])
        return stopped
    }
}

extension HostDaemon {
    static func resetAsks(_ paths: HostPaths) -> URL { paths.state.appendingPathComponent("sides-reset") }

    package static func sideReset(_ folder: String, paths: HostPaths) -> (ok: Bool, line: String) {
        let folder = standard(folder)
        if HostLock.held(paths.lock) {
            let asks = resetAsks(paths)
            let before = (try? String(contentsOf: asks, encoding: .utf8)) ?? ""
            do {
                try HostPaths.privateFile(Data((before + folder + "\n").utf8), to: asks)
            } catch {
                return (false, "kore-host: couldn't ask the running box: \(error)")
            }
            guard let text = try? String(contentsOf: paths.pid, encoding: .utf8), let pid = Int32(text.trimmingCharacters(in: .whitespacesAndNewlines)), kill(pid, SIGUSR1) == 0 else {
                return (false, "kore-host: the box is running but didn't take the signal; it resets \(folder) at its next start")
            }
            return (true, "asked the running box to run \(folder) here; see kore-host logs")
        }
        let sides = HostSides(state: paths.state)
        if sides.unreadable != nil { return (false, "kore-host: \(HostSides.unreadableLine) (\(paths.state.appendingPathComponent("sides.json").path)): move it aside, then run this again") }
        do {
            guard let next = try sides.reset(folder) else { return (false, "kore-host: \(folder) has no switch here") }
            HostJournal.audit("side reset", ["folder": folder, "gen": "\(next.gen)", "how": "cli"])
            return (true, "\(folder) runs on this box now")
        } catch {
            return (false, "kore-host: couldn't save the switch: \(error)")
        }
    }

    func resetAskedSides() {
        let asks = Self.resetAsks(paths)
        guard let text = try? String(contentsOf: asks, encoding: .utf8) else { return }
        try? FileManager.default.removeItem(at: asks)
        if sides?.unreadable != nil { sides = HostSides(state: paths.state).swept { [weak self] in self?.expireSides() } }
        guard let sides else { return }
        for folder in Set(text.split(separator: "\n").map(String.init).filter { !$0.isEmpty }) {
            let op = sides.side(of: folder)?.side.pending?.op
            guard let next = try? sides.reset(folder) else {
                HostJournal.note("side reset failed", ["folder": folder, "unreadable": sides.unreadable == nil ? "no" : "yes"], level: .error)
                continue
            }
            freed(folder, op: op)
            HostJournal.audit("side reset", ["folder": folder, "gen": "\(next.gen)", "how": "console"])
        }
    }

    func homeSides() {
        guard let sides, sides.unreadable == nil else { return }
        let book = devices.read().map { Set($0.map { $0.id.uuidString.lowercased() }) }
        let names = GrantStore(paths.grants).names()
        let gone: (String) -> Bool = { host in
            if UUID(uuidString: host) != nil { return book.map { !$0.contains(host.lowercased()) } ?? false }
            return names.map { !$0.contains(host) } ?? false
        }
        let pending = Dictionary(sides.all.map { ($0.key, $0.value.pending?.op) }, uniquingKeysWith: { a, _ in a })
        guard let moved = try? sides.home(where: gone) else { return }
        for folder in moved {
            freed(folder, op: pending[folder] ?? nil)
            HostJournal.audit("side home", ["folder": folder])
        }
    }

    private func freed(_ folder: String, op: String?) {
        let inside = chats.filter { SyncPaths.within(HostDaemon.standard($0.record.folder), folder) }
        if let op { for hc in inside where hc.record.moving?.moveId.hasPrefix(op) == true { unfreeze(hc) } }
        broadcast(chats: inside)
    }
}

