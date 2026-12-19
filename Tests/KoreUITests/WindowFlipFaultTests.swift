import Foundation
import HostClient
import LinkProtocol
import Testing

@testable import KoreUI
@testable import src

extension WindowFlipTests {
    enum Fault: Sendable, Hashable, CustomTestStringConvertible {
        case getDown, getOldHost, boxFull
        case prepareStale, prepareBusy, prepareSaveFails, prepareWontStop, prepareLost
        case stage(Int, String)
        case settle(String)
        case commitRefused, commitLostDid, commitLostDidnt, commitLostThenGetDown
        case finish(Int), finishLostDid(Int)
        case resumeLostDid, resumeLostDidnt

        static let all: [Fault] = [
            .getDown, .getOldHost, .boxFull,
            .prepareStale, .prepareBusy, .prepareSaveFails, .prepareWontStop, .prepareLost,
            .stage(0, "the box refused to let the chat go"), .stage(1, "rsync failed"), .stage(1, "the copy didn't match the box's"),
            .stage(0, "no room left on this Mac"),
            .settle("Sync paused · not switched"), .settle("Sync wants to delete 40 files · not switched"), .settle("mybox is still syncing · not switched"),
            .commitRefused, .commitLostDid, .commitLostDidnt, .commitLostThenGetDown,
            .finish(0), .finish(1), .finishLostDid(0), .finishLostDid(1),
            .resumeLostDid, .resumeLostDidnt,
        ]

        var testDescription: String { "\(self)" }

        func applies(_ way: WindowFlip.Way) -> Bool {
            switch self {
            case .resumeLostDid, .resumeLostDidnt: way == .toBox
            default: true
            }
        }

        var ends: End {
            switch self {
            case .commitLostDid, .commitLostThenGetDown, .finish, .finishLostDid, .resumeLostDid, .resumeLostDidnt: .new
            default: .old
            }
        }
    }

    enum End: Sendable, Equatable { case old, new }

    struct Crash: Sendable, CustomTestStringConvertible {
        var way: WindowFlip.Way
        var at: String
        var testDescription: String { "\(way.rawValue) at \(at)" }

        static let all: [Crash] =
            ["prepare", "stage c1", "stage c2", "commit", "before install c1", "install c1", "install c2"].map { Crash(way: .toMac, at: $0) }
            + ["prepare", "stage a111", "commit", "finish a111", "finish b222", "resume b-a111"].map { Crash(way: .toBox, at: $0) }
    }

    @MainActor final class Far {
        static let mine = "a1110000-0000-4000-8000-000000000000"
        static let yours = "b2220000-0000-4000-8000-000000000000"
        let r: Rig
        let way: WindowFlip.Way
        let local: Workspace
        var side = WindowSide()
        var baseline = WindowSide()
        var faults: Set<Fault>
        var running: [String] = []
        var calls: [String] = []
        var installs: [String: String] = [:]
        var sent: [String: String] = [:]
        var continues: [String] = []
        var taken: Set<String> = []
        var crashAt: String?
        var dead = false
        var snapshot: Data?
        var openAtCrash: Set<String> = []
        var resumedAtCrash = 0
        var recovered = "-"

        init(_ r: Rig, _ way: WindowFlip.Way, _ faults: Set<Fault> = [], crashAt: String? = nil) {
            (self.r, self.way, self.faults, self.crashAt) = (r, way, faults, crashAt)
            local = Workspace(folder: r.mac, restore: false)
            if way == .toBox {
                side = WindowSide(host: "mac", gen: 1, op: "before")
                let (a, b) = (r.localTab(Self.mine, "Mine"), r.localTab(Self.yours, "Yours", provider: .codex))
                local.tabs = [a, b]
                local.select(a)
                WindowFlipping.busy = { [weak a] in $0 === a?.chat }
            } else {
                running = ["c2"]
            }
            if faults.contains(.prepareBusy) { side.pending = WindowSide.Pending(op: "other", to: way == .toMac ? "mac" : WindowSide.box, at: 0) }
            baseline = side
            plug()
        }

        var hosts: URL { r.root.appendingPathComponent("hosts") }
        var journalFile: URL { hosts.appendingPathComponent("flips.json") }
        var lost: MoveResult { MoveResult(id: "t", ok: false, message: "mybox didn't answer") }
        var gone: MoveFailure { MoveFailure("mybox didn't answer") }

        var flip: WindowFlip {
            switch way {
            case .toMac:
                let chats = [FlipChat(from: "c1", provider: "claude", title: "Plan"), FlipChat(from: "c2", provider: "codex", title: "Fix")]
                return WindowFlip(way: .toMac, alias: "mybox", box: "/home/me/app", mac: r.mac.path, chats: chats, front: "c2")
            case .toBox: return r.toBox(local, front: Self.mine)
            }
        }

        func once(_ fault: Fault) -> Bool { faults.remove(fault) != nil }

        func crash(_ point: String) -> Bool {
            guard crashAt == point, !dead else { return false }
            dead = true
            crashAt = nil
            snapshot = try? Data(contentsOf: journalFile)
            openAtCrash = Set([Self.mine, Self.yours].filter { Workspace.localTab(session: $0) != nil })
            resumedAtCrash = r.resumedHere.count
            return true
        }

        func answer(_ phase: SidePhase, _ flip: WindowFlip) -> MoveResult {
            calls.append("side." + phase.rawValue)
            if dead { return lost }
            switch phase {
            case .get:
                if once(.getDown) || (faults.contains(.commitLostThenGetDown) && calls.contains("side.commit")) { return lost }
                if once(.getOldHost) { return MoveResult(id: "t", ok: false, code: .deniedControl, message: "mybox's Kore can't switch windows yet") }
                if once(.boxFull) {
                    var result = MoveResult(id: "t", ok: true)
                    result.side = side
                    result.free = 1_000_000
                    return result
                }
            case .prepare:
                if once(.prepareStale) {
                    side.gen += 1
                    baseline = side
                }
                if let pending = side.pending, pending.op != flip.id { return MoveResult(id: "t", ok: false, code: .busy, message: "mybox is switching this window already") }
                if flip.gen != side.gen { return MoveResult(id: "t", ok: false, code: .conflict, message: "The window switched on another device") }
                if once(.prepareSaveFails) { return MoveResult(id: "t", ok: false, message: "mybox couldn't save the switch") }
                if side.pending == nil { side.pending = WindowSide.Pending(op: flip.id, to: flip.way == .toMac ? "mac" : WindowSide.box, at: 0, interrupted: running) }
                if once(.prepareWontStop) { return MoveResult(id: "t", ok: false, message: "“Fix” didn't stop") }
                if once(.prepareLost) || crash("prepare") { return lost }
            case .commit:
                if side.op == flip.id, side.pending == nil { break }
                if once(.commitLostDidnt) { return lost }
                guard let pending = side.pending, pending.op == flip.id, !once(.commitRefused) else {
                    return MoveResult(id: "t", ok: false, code: .conflict, message: "mybox didn't take the switch")
                }
                side = WindowSide(host: pending.to, gen: side.gen + 1, op: flip.id)
                if once(.commitLostDid) || faults.contains(.commitLostThenGetDown) || crash("commit") { return lost }
            case .abort:
                if side.pending?.op == flip.id { side.pending = nil }
            }
            var result = MoveResult(id: "t", ok: true)
            result.side = side
            result.chats = way == .toMac ? ["c1", "c2"] : []
            return result
        }

        func stageFault(_ at: Int) -> String? {
            for case .stage(let i, let why) in Array(faults) where i == at {
                faults.remove(.stage(i, why))
                return why
            }
            return nil
        }

        func settle() -> String? {
            calls.append("settle")
            if dead { return "mybox didn't answer · not switched" }
            for case .settle(let line) in Array(faults) {
                faults.remove(.settle(line))
                return line
            }
            return nil
        }

        func stageHere(_ flip: WindowFlip, _ at: Int) -> Result<ChatMoves.Staged, MoveFailure> {
            let chat = flip.chats[at]
            calls.append("stage " + chat.from)
            if dead { return .failure(gone) }
            if let why = stageFault(at) { return .failure(MoveFailure(why)) }
            let info = MoveInfo(
                moveId: flip.moveId(at), chatId: chat.from, provider: chat.provider, sessionId: r.session(chat.from), folders: [], root: "", files: [], gen: chat.gen,
                title: chat.title)
            let staged = ChatMoves.Staged(info: info, chatId: chat.from, gen: chat.gen, boxFolder: flip.box, macFolder: flip.mac, ready: URL(fileURLWithPath: "/nowhere"), files: [])
            return crash("stage " + chat.from) ? .failure(gone) : .success(staged)
        }

        func install(_ staged: ChatMoves.Staged) -> Result<FlipLanded, MoveFailure> {
            let id = staged.chatId
            calls.append("install " + id)
            if dead || crash("before install " + id) { return .failure(gone) }
            let at = id == "c1" ? 0 : 1
            if once(.finish(at)) { return .failure(MoveFailure("the copy couldn't replace the old one")) }
            let session = r.session(id)
            if installs[id] == nil {
                installs[id] = session
                r.store.keep(
                    MovedChat(
                        alias: "mybox", boxChat: id, boxFolder: "/home/me/app", macFolder: r.mac.path, provider: staged.info.provider, session: session, gen: 1,
                        title: staged.info.title))
            }
            if once(.finishLostDid(at)) || crash("install " + id) { return .failure(gone) }
            return .success(FlipLanded(session: session, title: staged.info.title, settings: ChatSettings()))
        }

        func stageThere(_ flip: WindowFlip, _ at: Int) -> Result<Void, MoveFailure> {
            let short = String(flip.chats[at].from.prefix(4))
            calls.append("stage " + short)
            if dead { return .failure(gone) }
            if let why = stageFault(at) { return .failure(MoveFailure(why)) }
            return crash("stage " + short) ? .failure(gone) : .success(())
        }

        func finishThere(_ flip: WindowFlip, _ at: Int) -> Result<String, MoveFailure> {
            let from = flip.chats[at].from
            let short = String(from.prefix(4))
            calls.append("finish " + short)
            if dead { return .failure(gone) }
            if once(.finish(at)) { return .failure(MoveFailure("mybox couldn't take the chat")) }
            let id = sent[from] ?? "b-" + short
            sent[from] = id
            if once(.finishLostDid(at)) || crash("finish " + short) { return .failure(gone) }
            return .success(id)
        }

        func resumeThere(_ id: String, _ continuation: String) -> Bool {
            calls.append("resume " + id)
            if dead || once(.resumeLostDidnt) { return false }
            guard taken.insert(continuation).inserted else { return true }
            continues.append(id)
            return !(once(.resumeLostDid) || crash("resume " + id))
        }

        func plug() {
            var steps = WindowFlipping.steps
            steps.side = { [self] _, phase, flip in answer(phase, flip) }
            steps.settle = { [self] _, _, _ in settle() }
            steps.stageHere = { [self] _, flip, at in stageHere(flip, at) }
            steps.installHere = { [self] _, staged in install(staged) }
            steps.unstageHere = { [self] _, flip, at in calls.append("unstage " + flip.chats[at].from) }
            steps.stageThere = { [self] _, flip, at in stageThere(flip, at) }
            steps.finishThere = { [self] _, flip, at, _ in finishThere(flip, at) }
            steps.unstageThere = { [self] _, flip, at in calls.append("unstage " + flip.chats[at].from.prefix(4)) }
            steps.resumeThere = { [self] _, id, continuation, _ in resumeThere(id, continuation) }
            steps.reclaimThere = { [self] _, flip, at in
                calls.append("reclaim " + flip.chats[at].from)
                return !dead
            }
            steps.room = { _, _, _ in nil }
            WindowFlipping.steps = steps
        }

        func recover() async {
            faults = []
            if dead {
                dead = false
                for session in [Self.mine, Self.yours] where !openAtCrash.contains(session) {
                    if let (window, tab) = Workspace.localTab(session: session) { window.close(tab, remember: false) }
                }
                r.resumedHere = Array(r.resumedHere.prefix(resumedAtCrash))
                if let snapshot { try? snapshot.write(to: journalFile) } else { try? FileManager.default.removeItem(at: journalFile) }
            }
            WindowFlipping.journal = WindowFlips(root: hosts)
            if let left = WindowFlipping.journal.flip(mac: r.mac.path) {
                recovered = "\(left.stage) \(left.chats.map { "\($0.from.prefix(4)):\($0.interrupted)" })"
                await r.run(left)
            }
        }

        var end: End? {
            let here = local.tabs.compactMap { $0.chat?.sessionId }
            let idle = r.journal.all.isEmpty
            switch way {
            case .toMac:
                let all = ["c1", "c2"]
                if idle, side == baseline, installs.isEmpty, here.isEmpty { return .old }
                if idle, side.host == "mac", side.gen == baseline.gen + 1, side.pending == nil, installs.keys.sorted() == all, here.sorted() == all.map(r.session).sorted(),
                    r.resumedHere == [r.session("c2")]
                {
                    return .new
                }
            case .toBox:
                let all = [Self.mine, Self.yours]
                if idle, side == baseline, sent.isEmpty, here.sorted() == all { return .old }
                if idle, side.onBox, side.gen == baseline.gen + 1, side.pending == nil, sent.keys.sorted() == all, here.isEmpty,
                    Set(r.opened.compactMap { $0 }) == ["b-a111", "b-b222"], continues == ["b-a111"]
                {
                    return .new
                }
            }
            return nil
        }

        var told: String {
            let here = local.tabs.compactMap { $0.chat?.sessionId }
            return "calls \(calls) · side \(side) · line \(SideFlips.shared.lines[r.mac.path] ?? "none") · kept \(r.journal.all.count) · here \(here) · sent \(sent) · opened \(r.opened) · continues \(continues) · resumed \(r.resumedHere) · recovered \(recovered)"
        }
    }

    @Suite("A flip ends whole on one side, whatever fails") @MainActor
    struct FlipFaultTests {
        @Test(arguments: [WindowFlip.Way.toMac, .toBox], Fault.all)
        func aFaultAtAnyAckLeavesTheWindowWhollyOnOneSide(_ way: WindowFlip.Way, _ fault: Fault) async throws {
            guard fault.applies(way) else { return }
            let r = try Rig()
            defer { r.finish() }
            let far = Far(r, way, [fault])
            await r.run(far.flip)
            if far.end == nil { #expect(!r.journal.all.isEmpty, "half switched with nothing kept to finish it · \(far.told)") }
            if fault.ends == .old { #expect(SideFlips.shared.lines[r.mac.path] != nil, "not switched, and nothing said so") }
            await far.recover()
            #expect(far.end == fault.ends, "\(far.told)")
        }

        @Test(arguments: Crash.all)
        func thisMacQuittingAnywhereFinishesTheFlipOnceAfterItRestarts(_ crash: Crash) async throws {
            let r = try Rig()
            defer { r.finish() }
            let far = Far(r, crash.way, crashAt: crash.at)
            await r.run(far.flip)
            #expect(far.dead, "never reached \(crash.at) · \(far.told)")
            await far.recover()
            #expect(far.end == .new, "\(far.told)")
        }

        @Test(arguments: [WindowFlip.Way.toMac, .toBox], 1...8)
        func thisMacUnableToSaveTheSwitchFromAnyPointOnEndsItWhole(_ way: WindowFlip.Way, _ from: Int) async throws {
            let r = try Rig()
            defer { r.finish() }
            let far = Far(r, way)
            var saves = 0
            WindowFlipping.journal.write = { data, url in
                saves += 1
                if saves >= from { throw CocoaError(.fileWriteOutOfSpace) }
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: url, options: .atomic)
            }
            await r.run(far.flip)
            #expect(far.end == (from <= (way == .toBox ? 5 : 4) ? .old : .new), "\(far.told)")
        }

        @Test(arguments: [WindowFlip.Way.toMac, .toBox])
        func anUnreadableJournalStopsANewFlipBeforeTheBoxIsAskedAndKeepsTheFile(_ way: WindowFlip.Way) async throws {
            let r = try Rig()
            defer { r.finish() }
            let far = Far(r, way)
            try FileManager.default.createDirectory(at: far.hosts, withIntermediateDirectories: true)
            try Data("{".utf8).write(to: far.journalFile)
            WindowFlipping.journal = WindowFlips(root: far.hosts)
            await r.run(far.flip)
            #expect(!far.calls.contains("side.prepare") && far.end == .old, "\(far.told)")
            #expect(try Data(contentsOf: far.journalFile) == Data("{".utf8))
            #expect(SideFlips.shared.lines[r.mac.path] != nil)
        }

        @Test func aMacWithoutRoomForTheWindowRefusesToTakeIt() {
            let flips = SideFlips.shared
            let saved = flips.free
            let mac = "/nowhere/\(UUID().uuidString)"
            defer {
                flips.free = saved
                flips.note(mac, nil)
            }
            flips.free = { _ in 1_000_000_000 }
            #expect(!flips.begin(mac) && !flips.flipping.contains(mac))
            #expect(flips.lines[mac]?.hasSuffix("free on this Mac · not switched") == true)
        }
    }
}
