import AppKit
import HostClient
import KoreCore
import LinkProtocol
import src
import SwiftUI

struct FlipLanded: Equatable {
    var session: String
    var title: String?
    var settings: ChatSettings?
}

@MainActor
struct FlipSteps {
    var side: @MainActor (HostConnection, SidePhase, WindowFlip) async -> MoveResult
    var settle: @MainActor (SyncPair, HostConnection, @escaping @MainActor (Int) -> Void) async -> String?
    var stageHere: @MainActor (HostConnection, WindowFlip, Int) async -> Result<ChatMoves.Staged, MoveFailure>
    var installHere: @MainActor (HostConnection, ChatMoves.Staged) async -> Result<FlipLanded, MoveFailure>
    var unstageHere: @MainActor (HostConnection, WindowFlip, Int) async -> Void
    var stageThere: @MainActor (HostConnection, WindowFlip, Int) async -> Result<Void, MoveFailure>
    var finishThere: @MainActor (HostConnection, WindowFlip, Int, ChatSettings) async -> Result<String, MoveFailure>
    var unstageThere: @MainActor (HostConnection, WindowFlip, Int) async -> Void
    var resumeThere: @MainActor (HostConnection, String, String, String) async -> Bool
    var reclaimThere: @MainActor (HostConnection, WindowFlip, Int) async -> Bool
    var room: @MainActor (HostConnection, WindowFlip, MoveResult) -> String?

    static let live = FlipSteps(
        side: { connection, phase, flip in
            var args = ControlArgs(folder: flip.box, phase: phase.rawValue, gen: flip.gen, moveId: flip.id, host: ChatMoving.engine(connection)?.name)
            args.side = flip.way == .toMac ? "mac" : WindowSide.box
            if phase == .commit, flip.way == .toMac { args.released = flip.chats.filter { $0.ready != nil }.map(\.from) }
            let answer = await connection.move(.windowSide, args, resend: phase != .prepare)
            if let side = answer.side { MacSides.shared.heard(flip.alias, flip.box, side) }
            return answer
        },
        settle: { pair, connection, progress in
            let name = NodeNames.name(connection.alias)
            guard let moves = ChatMoving.engine(connection) else { return "\(name) isn't an SSH alias Kore can use" }
            guard let sync = SyncPairList.shared.acquire(pair, connection: connection) else { return "\(name) isn't syncing with this Mac · not switched" }
            defer { SyncPairList.shared.relinquish(sync) }
            sync.go()
            var best = Int.max, stuck = 0
            let said = FlipSaid()
            while stuck < WindowFlipping.settleTries {
                if sync.askDeletes != nil || sync.notice?.hasPrefix("Sync paused") == true { return (sync.notice ?? "Sync paused") + " · not switched" }
                if await moves.flush(folder: pair.box, sync: sync, refused: { said.line = $0 }, progress: progress) {
                    if let clash = sync.notice, clash.hasPrefix("Can't sync") { WindowFlipping.notes[pair.mac] = clash }
                    return nil
                }
                if let line = said.line { return line + " · not switched" }
                let left = sync.unsettled
                (best, stuck) = left < best ? (left, 0) : (best, stuck + 1)
            }
            return "\(name) is still syncing · \(best == Int.max ? "" : "\(best) left · ")not switched"
        },
        stageHere: { connection, flip, at in
            guard let moves = ChatMoving.engine(connection) else { return .failure(MoveFailure("\(NodeNames.name(flip.alias)) isn't an SSH alias Kore can use")) }
            let chat = flip.chats[at]
            return await moves.stage(chatId: chat.from, gen: chat.gen, boxFolder: flip.box, macFolder: flip.mac, moveId: flip.moveId(at))
        },
        installHere: { connection, staged in
            guard let moves = ChatMoving.engine(connection) else { return .failure(MoveFailure("Can't reach the box")) }
            return await moves.install(staged).map { FlipLanded(session: $0.moved.session, title: $0.title, settings: $0.settings) }
        },
        unstageHere: { connection, flip, at in
            await ChatMoving.engine(connection)?.unstage(chatId: flip.chats[at].from, gen: flip.chats[at].gen, moveId: flip.moveId(at))
        },
        stageThere: { connection, flip, at in
            guard let moves = ChatMoving.engine(connection) else { return .failure(MoveFailure("\(NodeNames.name(flip.alias)) isn't an SSH alias Kore can use")) }
            return await moves.stageSend(WindowFlipping.sending(flip, at), moveId: flip.moveId(at)).map { _ in () }
        },
        finishThere: { connection, flip, at, settings in
            guard let moves = ChatMoving.engine(connection) else { return .failure(MoveFailure("Can't reach the box")) }
            let moved = WindowFlipping.sending(flip, at)
            let staged = ChatMoves.StagedSend(moved: moved, moveId: flip.moveId(at), sent: flip.chats[at].sent)
            switch await moves.finishSend(staged, title: flip.chats[at].title, settings: settings, mirrored: ChatMirrors.shared.count(moved)) {
            case .failure(let failure): return .failure(failure)
            case .success(let back):
                let places = ChatMoving.places
                places.noteGen(flip.alias, back.chatId, moved.gen + 1)
                places.carried(
                    alias: flip.alias, chatId: back.chatId, tier: back.settings.arsenal, whole: true, notes: back.notes,
                    context: back.settings.contextReading, reminder: back.settings.reminder ?? settings.reminder)
                return .success(back.chatId)
            }
        },
        unstageThere: { connection, flip, at in
            await ChatMoving.engine(connection)?.unsend(ChatMoves.StagedSend(moved: WindowFlipping.sending(flip, at), moveId: flip.moveId(at)))
        },
        resumeThere: { connection, id, continuation, text in
            await connection.call(id, .send(text: text, files: [], queued: nil, id: continuation)).ok
        },
        reclaimThere: { connection, flip, at in
            await ChatMoving.engine(connection)?.unstage(chatId: flip.chats[at].from, gen: flip.chats[at].gen, moveId: flip.moveId(at), reclaim: true) ?? false
        },
        room: { connection, flip, now in
            let name = NodeNames.name(flip.alias)
            func short(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }
            if flip.way == .toMac {
                guard let need = now.sessionBytes.map({ $0 * 3 }), let free = SideFlips.shared.free(flip.mac), free - need < SideFlips.minFree else { return nil }
                return "The chats need \(short(need)) and this Mac has \(short(free)) free · not switched"
            }
            guard let moves = ChatMoving.engine(connection), let free = now.stateFree else { return nil }
            let need = flip.chats.reduce(Int64(0)) { $0 + moves.sessionBytes(provider: $1.provider, session: $1.from, folder: flip.mac) } * 2
            return free - need < SideFlips.minFree ? "The chats need \(short(need)) and \(name) has \(short(free)) free · not switched" : nil
        })
}

@MainActor
enum WindowFlipping {
    static var journal: WindowFlips = .shared
    static var steps = FlipSteps.live
    static var settleTries = 4
    static var busy: @MainActor (Chat) -> Bool = { $0.isWorking || $0.approvals.ask != nil }
    static var files: [String: [URL]] = [:]
    static var fronts: [String: String] = [:]
    static var shells: [String: Int] = [:]
    static var notes: [String: String] = [:]
    static var saving: @MainActor (FileDocument) async -> Bool = { file in
        guard file.save() else { return false }
        for _ in 0..<200 where file.box?.saving == true { try? await Task.sleep(for: .milliseconds(50)) }
        return !file.isDirty
    }

    static func sending(_ flip: WindowFlip, _ at: Int) -> MovedChat {
        let chat = flip.chats[at]
        if let moved = ChatMoving.places.store.session(chat.from), moved.alias == flip.alias { return moved }
        return MovedChat(alias: flip.alias, boxChat: chat.boxChat ?? "", boxFolder: flip.box, macFolder: flip.mac, provider: chat.provider, session: chat.from, gen: chat.gen, title: chat.title)
    }

    static let reask = "The window switched devices while you were waiting for an answer, and that question was lost. Ask it again."

    static func toMac(_ box: BoxBinding) {
        guard let workspace = box.workspace, let (pair, mac) = LocalCopy.pair(alias: box.alias, box: box.folder), let local = LocalCopy.localFolder(mac) else { return }
        let flips = SideFlips.shared
        guard SyncPairs.within(pair.box, box.folder) else { return flips.note(local, rootLine(SyncPairs.shown(box: pair.box))) }
        if let pending = journal.flip(mac: local) {
            if pending.landed != true { return pending.way == .toBox && pending.stage == .committed ? reverse(pending) : resume(pending) }
            try? journal.done(pending.id)
        }
        guard flips.begin(local) else { return }
        let tabs = workspace.tabs.filter { $0.agent == nil && $0.board == nil }
        var flip = WindowFlip(way: .toMac, alias: box.alias, box: pair.box, mac: local, chats: boxChats(tabs), front: Workspace.boxChatId(workspace.activeTab.chat))
        flip.shells = workspace.terminals.entries.count
        files[local] = tabs.compactMap { $0.file?.box?.path }.compactMap { ChatMoves.macFolder($0, pair: SyncPair(mac: mac, alias: box.alias, box: box.folder)) }
            .map { URL(fileURLWithPath: $0) }
        if let frame = workspace.window?.frame, Workspace.local(URL(fileURLWithPath: local)) == nil { LocalCopy.frames[local] = frame }
        start(flip, pair: pair, connection: box.connection)
    }

    static func toBox(_ workspace: Workspace) {
        guard workspace.box == nil, workspace.localCopy == nil, let mac = LocalCopy.localFolder(workspace.folder.path) else { return }
        guard let pair = SyncPairs.pair(mac: mac) ?? PairedBox.pairFor(workspace.folder), let boxFolder = ChatMoves.boxFolder(mac, pair: pair) ?? ChatMoves.boxFolder(workspace.folder.standardizedFileURL.path, pair: pair)
        else { return SideFlips.shared.note(mac, "\(SyncPairs.shown(mac: mac)) no longer syncs with a box") }
        let flips = SideFlips.shared
        guard (LocalCopy.localFolder(pair.mac) ?? pair.mac) == mac else { return flips.note(mac, rootLine(SyncPairs.shown(mac: pair.mac))) }
        if let pending = journal.flip(mac: mac) {
            if pending.landed != true { return pending.way == .toMac && pending.stage == .committed ? reverse(pending) : resume(pending) }
            try? journal.done(pending.id)
        }
        if let line = blocked(workspace) { return flips.note(mac, line) }
        guard flips.begin(mac) else { return }
        var flip = WindowFlip(way: .toBox, alias: pair.alias, box: pair.box, mac: mac, chats: localChats(workspace.tabs), front: workspace.activeTab.chat?.sessionId)
        flip.chats = grouped(flip.chats, in: workspace)
        flip.shells = workspace.terminals.entries.count
        if let frame = workspace.window?.frame { LocalCopy.frames[BoxBinding.key(BoxPlace(alias: pair.alias, folder: boxFolder))] = frame }
        start(flip, pair: pair, connection: BoxBinding.connection(pair.alias))
    }

    static func look(_ box: BoxBinding) async {
        guard box.connection.isOnline, let (pair, mac) = LocalCopy.pair(alias: box.alias, box: box.folder) else { return }
        _ = await steps.side(box.connection, .get, WindowFlip(way: .toMac, alias: box.alias, box: pair.box, mac: mac, chats: []))
    }

    static func boxChats(_ tabs: [ChatTab]) -> [FlipChat] {
        var seen: Set<String> = []
        return tabs.compactMap { tab in
            guard tab.agent == nil, let chat = tab.chat, let services = chat.services as? BoxChatServices, services.creating == false, let id = services.chatId,
                ChatPlaces.shared.replica(chat) == nil, seen.insert(id).inserted
            else { return nil }
            return FlipChat(from: id, provider: chat.provider.id, title: chat.title)
        }
    }

    static func localChats(_ tabs: [ChatTab]) -> [FlipChat] {
        var seen: Set<String> = []
        return tabs.compactMap { tab in
            guard tab.agent == nil, let chat = tab.chat, !(chat.services is BoxChatServices), chat.hasConversation, let session = chat.sessionId,
                seen.insert(session).inserted
            else { return nil }
            var flipped = FlipChat(from: session, provider: chat.provider.id, title: chat.title)
            if let moved = ChatMoving.places.store.session(session) {
                flipped.boxChat = moved.boxChat
                flipped.gen = moved.gen
            }
            return flipped
        }
    }

    static func start(_ flip: WindowFlip, pair: SyncPair?, connection: HostConnection) {
        connection.retain()
        Task { @MainActor in
            defer { connection.release() }
            guard await ChatMoving.online(connection) else { return SideFlips.shared.end(flip.mac, line: "Can't reach \(NodeNames.name(flip.alias)) · not switched") }
            await run(flip, pair: pair, connection: connection)
        }
    }

    static func recover() {
        for flip in journal.all { resume(flip) }
    }

    static func resume(_ flip: WindowFlip) {
        let flips = SideFlips.shared
        guard !flips.flipping.contains(flip.mac) else { return }
        flips.hold(flip.mac)
        let connection = BoxBinding.connection(flip.alias)
        connection.retain()
        Task { @MainActor in
            defer { connection.release() }
            guard await ChatMoving.online(connection) else {
                return flips.end(flip.mac, line: "Can't reach \(NodeNames.name(flip.alias)) · the switch finishes when it's back")
            }
            await run(flip, pair: SyncPairs.pair(alias: flip.alias, box: flip.box), connection: connection)
        }
    }

    static func run(_ start: WindowFlip, pair: SyncPair?, connection: HostConnection) async {
        var flip = start
        let flips = SideFlips.shared
        let name = NodeNames.name(flip.alias)
        let mac = flip.mac
        func keep() -> Bool { (try? journal.keep(flip)) != nil }
        func stop(_ line: String?) {
            try? journal.done(flip.id)
            flips.end(mac, line: line)
        }
        if journal.unreadable { return flips.end(mac, line: "This Mac can't read its switch record · not switched") }
        freeze(flip, true)
        defer { freeze(start, false) }
        if flip.stage != .starting {
            let now = await steps.side(connection, .get, flip)
            guard now.ok, let side = now.side else { return flips.end(mac, line: "Can't check the switch on \(name) · it finishes when it can") }
            if side.op == flip.id, side.pending == nil {
                flip.stage = .committed
            } else if side.pending?.op != flip.id {
                await undo(&flip, connection, told: false, all: true)
                return stop("The switch didn't finish · \(flip.way == .toMac ? name : "this Mac") kept the window")
            }
        }
        if flip.stage == .starting {
            if let other = inside(flip) { return stop("Close “\(other)” first · it's inside this window's folder") }
            let now = await steps.side(connection, .get, flip)
            guard now.ok, let side = now.side else { return stop(now.message ?? "Can't reach \(name) · not switched") }
            flip.gen = side.gen
            if let free = now.free, free < SideFlips.minFree {
                return stop("Only \(ByteCountFormatter.string(fromByteCount: free, countStyle: .file)) free on \(name) · not switched")
            }
            if let line = steps.room(connection, flip, now) { return stop(line) }
            if let file = await unsaved(flip) { return stop("Couldn't save “\(file)” · not switched") }
            guard keep() else { return stop("This Mac couldn't save the switch · not switched") }
            if flip.way == .toBox {
                await stopHere(&flip)
                guard keep() else {
                    await undo(&flip, connection, told: false, all: false)
                    return stop("This Mac couldn't save the switch · not switched")
                }
            }
            flips.note(mac, "Stopping…")
            let prepared = await steps.side(connection, .prepare, flip)
            guard prepared.ok, let side = prepared.side else {
                await undo(&flip, connection, told: true, all: false)
                return stop(prepared.message.map { $0 + " · not switched" } ?? "Not switched")
            }
            if flip.way == .toMac {
                let interrupted = Set(side.pending?.interrupted ?? [])
                let asked = Set(side.pending?.asked ?? [])
                let known = Dictionary(flip.chats.map { ($0.from, $0) }) { a, _ in a }
                flip.chats = (prepared.chats ?? []).map { id in
                    var chat = known[id] ?? FlipChat(from: id, provider: connection.chats[id]?.provider ?? "claude", title: connection.chats[id]?.title ?? "Chat")
                    chat.interrupted = interrupted.contains(id)
                    chat.asked = asked.contains(id) ? true : nil
                    chat.gen = ChatMoving.places.gen(flip.alias, id)
                    return chat
                }
            }
            flip.stage = .prepared
            guard keep() else {
                await undo(&flip, connection, told: true)
                return stop("This Mac couldn't save the switch · not switched")
            }
        }
        if flip.stage == .prepared {
            for at in flip.chats.indices where !flip.chats[at].staged {
                flips.note(mac, "Copying \(at + 1) of \(flip.chats.count)…")
                let failure: MoveFailure?
                if flip.way == .toMac {
                    switch await steps.stageHere(connection, flip, at) {
                    case .success(let staged):
                        flip.chats[at].ready = staged
                        flip.chats[at].settings = staged.info.settings
                        failure = nil
                    case .failure(let why): failure = why.code == .goneSession ? nil : why
                    }
                } else {
                    if case .failure(let why) = await steps.stageThere(connection, flip, at) { failure = why } else { failure = nil }
                }
                if let failure {
                    await undo(&flip, connection, told: true)
                    return stop("“\(flip.chats[at].title)” couldn't be copied · \(failure.line) · not switched")
                }
                flip.chats[at].staged = true
                guard keep() else {
                    await undo(&flip, connection, told: true)
                    return stop("This Mac couldn't save the switch · not switched")
                }
            }
            if let file = await unsaved(flip) {
                await undo(&flip, connection, told: true)
                return stop("Couldn't save “\(file)” · not switched")
            }
            if let pair {
                flips.note(mac, "Syncing…")
                if let line = await steps.settle(pair, connection, { left in if left > 0 { flips.note(mac, "\(left) change\(left == 1 ? "" : "s") still syncing…") } }) {
                    await undo(&flip, connection, told: true)
                    return stop(line)
                }
            }
            let committed = await steps.side(connection, .commit, flip)
            if !committed.ok {
                let now = await steps.side(connection, .get, flip)
                guard now.ok, let side = now.side else { return flips.end(mac, line: "Can't check the switch on \(name) · it finishes when it can") }
                guard side.op == flip.id, side.pending == nil else {
                    await undo(&flip, connection, told: true)
                    return stop((committed.message ?? "Not switched") + " · not switched")
                }
            }
            flip.stage = .committed
            if !keep() { flips.note(mac, "This Mac couldn't save the switch") }
        }
        var gone: [String] = []
        for at in flip.chats.indices where !flip.chats[at].moved && flip.chats[at].staged {
            flips.note(mac, "Finishing \(at + 1) of \(flip.chats.count)…")
            if flip.way == .toMac {
                guard let staged = flip.chats[at].ready else {
                    flip.chats[at].staged = false
                    gone.append(flip.chats[at].title)
                    continue
                }
                var installed = await steps.installHere(connection, staged)
                if case .failure(let failure) = installed, failure.code == .goneSession, case .success(let again) = await steps.stageHere(connection, flip, at) {
                    flip.chats[at].ready = again
                    installed = await steps.installHere(connection, again)
                }
                switch installed {
                case .success(let landed):
                    flip.chats[at].to = landed.session
                    if let settings = landed.settings { flip.chats[at].settings = settings }
                case .failure(let failure):
                    _ = keep()
                    return flips.end(mac, line: stuckLine(flip, failure))
                }
            } else {
                let settings = flip.chats[at].settings ?? ChatSettings()
                switch await steps.finishThere(connection, flip, at, settings) {
                case .success(let id): flip.chats[at].to = id
                case .failure(let failure):
                    _ = keep()
                    return flips.end(mac, line: stuckLine(flip, failure))
                }
            }
            _ = keep()
        }
        if flip.chats.contains(where: { $0.staged && !$0.moved }) {
            _ = keep()
            return flips.end(mac, line: "Finishing the switch · press the switch to try again")
        }
        let left = gone.isEmpty ? nil : "“\(gone[0])”\(gone.count > 1 ? " and \(gone.count - 1) more" : "") had nothing to move"
        if flip.way == .toMac {
            landHere(&flip)
            if let kept = journal.flip(mac: mac), kept.id == flip.id, kept.chats.count == flip.chats.count {
                for at in flip.chats.indices where kept.chats[at].resumed == true { flip.chats[at].resumed = true }
            }
            if flip.chats.contains(where: { $0.interrupted && $0.resumed != true && $0.to != nil }) {
                flip.landed = true
                if !keep() { try? journal.done(flip.id) }
                return flips.end(mac, line: left ?? unclosed.removeValue(forKey: mac) ?? pair.flatMap { notes.removeValue(forKey: $0.mac) }, switched: true)
            }
        } else if await !landThere(&flip, connection) {
            _ = keep()
            return flips.end(mac, line: "Finishing the switch · \(name) didn't take Continue", switched: true)
        }
        try? journal.done(flip.id)
        flips.end(mac, line: left ?? unclosed.removeValue(forKey: mac) ?? pair.flatMap { notes.removeValue(forKey: $0.mac) }, switched: true)
    }

    static func resumed(session: String) {
        guard var flip = journal.all.first(where: { $0.chats.contains { $0.to == session } }), let at = flip.chats.firstIndex(where: { $0.to == session }) else { return }
        flip.chats[at].resumed = true
        if flip.landed == true, !flip.chats.contains(where: { $0.interrupted && $0.resumed != true && $0.to != nil }) {
            try? journal.done(flip.id)
        } else {
            _ = try? journal.keep(flip)
        }
    }

    static func resumeText(_ chat: FlipChat) -> String { chat.asked == true ? reask : "Continue" }

    private static func stopHere(_ flip: inout WindowFlip) async {
        let local = Workspace.local(URL(fileURLWithPath: flip.mac, isDirectory: true))
        var exits: [Chat] = []
        for at in flip.chats.indices {
            guard let (window, tab) = Workspace.localTab(session: flip.chats[at].from), let chat = tab.chat else { continue }
            flip.chats[at].interrupted = busy(chat)
            flip.chats[at].asked = chat.approvals.ask != nil ? true : nil
            flip.chats[at].sent = chat.continuesMessage
            flip.chats[at].sent?.text = nil
            flip.chats[at].settings = ChatSettings(of: chat, draft: true)
            if !chat.title.isEmpty { flip.chats[at].title = chat.title }
            chat.stop()
            window.close(tab, remember: false)
            exits.append(chat)
        }
        local?.terminals.shutdown()
        for chat in exits { await chat.exited() }
    }

    private static func undo(_ flip: inout WindowFlip, _ connection: HostConnection, told: Bool, all: Bool = true) async {
        for at in flip.chats.indices where flip.chats[at].staged || all {
            if flip.way == .toMac { await steps.unstageHere(connection, flip, at) } else { await steps.unstageThere(connection, flip, at) }
            flip.chats[at].staged = false
        }
        if told { _ = await steps.side(connection, .abort, flip) }
        guard flip.way == .toBox else { return }
        reopenHere(flip.chats, flip)
    }

    static func reopenHere(_ chats: [FlipChat], _ flip: WindowFlip) {
        guard let window = Workspace.local(URL(fileURLWithPath: flip.mac, isDirectory: true)) else { return }
        var anchor: ChatTab?
        for chat in chats {
            if let (_, tab) = Workspace.localTab(session: chat.from) {
                anchor = tab
                continue
            }
            guard let provider = Registry.provider(chat.provider) else { continue }
            window.open(SessionSummary(id: chat.from, agent: provider.historyAgent, title: chat.title, updated: .now), after: anchor)
            guard let (_, tab) = Workspace.localTab(session: chat.from) else { continue }
            anchor = tab
            if chat.interrupted, let opened = tab.chat { _ = Workspace.resumeLanded(opened, resumeText(chat)) }
        }
        regroup(chats, in: window)
        if let front = flip.front, let (_, tab) = Workspace.localTab(session: front) { window.select(tab) }
    }

    private static func landHere(_ flip: inout WindowFlip) {
        let url = URL(fileURLWithPath: flip.mac, isDirectory: true)
        let place = BoxPlace(alias: flip.alias, folder: flip.box)
        let boxWindow = Workspace.all.allObjects.first { !$0.isClosed && $0.box?.key == BoxBinding.key(place) }
        var front: String?
        for at in flip.chats.indices where flip.chats[at].moved {
            let chat = flip.chats[at]
            guard let session = chat.to, let record = ChatMoving.places.store.session(session) else { continue }
            if let senders = ArsenalRecords.read(chat.from) { ArsenalRecords.write(senders.merged(over: ArsenalRecords.read(session) ?? ArsenalRecord()), key: session) }
            if chat.interrupted, chat.resumed != true { Workspace.resumeOnLand[session] = resumeText(chat) }
            ChatMoving.land(record, title: chat.title, settings: chat.settings ?? ChatSettings(), whole: chat.settings != nil)
            if chat.from == flip.front { front = session }
        }
        let left = files.removeValue(forKey: flip.mac) ?? []
        if let window = Workspace.local(url) {
            for file in left { window.openFile(file) }
            if let front, let tab = window.tabs.first(where: { $0.chat?.sessionId == front }) { window.select(tab) }
            window.addShells(flip.shells)
        } else {
            files[flip.mac] = left
            fronts[flip.mac] = front
            shells[flip.mac] = flip.shells
        }
        ChatMoving.openLocal(url)
        if let boxWindow, closes(boxWindow, flip) {
            boxWindow.terminals.shutdown()
            boxWindow.window?.close()
        }
    }

    private static func landThere(_ flip: inout WindowFlip, _ connection: HostConnection) async -> Bool {
        let place = BoxPlace(alias: flip.alias, folder: flip.box)
        let ids = flip.chats.compactMap(\.to)
        let front = flip.chats.first { $0.from == flip.front }?.to
        for id in ids where id != front { ChatMoving.returned(alias: flip.alias, boxFolder: flip.box, chatId: id) }
        if let front { ChatMoving.returned(alias: flip.alias, boxFolder: flip.box, chatId: front) } else if ids.isEmpty { ChatMoving.openBox(place, nil) }
        if flip.shells > 0 { await boxWindow(place)?.addShells(flip.shells) }
        for at in flip.chats.indices where flip.chats[at].interrupted && flip.chats[at].resumed != true {
            guard let id = flip.chats[at].to else { continue }
            if await steps.resumeThere(connection, id, flip.moveId(at), resumeText(flip.chats[at])) {
                flip.chats[at].resumed = true
                _ = try? journal.keep(flip)
            }
        }
        if let window = Workspace.local(URL(fileURLWithPath: flip.mac, isDirectory: true)), closes(window, flip) { window.window?.close() }
        return !flip.chats.contains { $0.interrupted && $0.resumed != true && $0.to != nil }
    }
}

extension WindowFlipping {
    static func boxWindow(_ place: BoxPlace) async -> Workspace? {
        let key = BoxBinding.key(place)
        for _ in 0..<50 {
            if let window = Workspace.all.allObjects.first(where: { !$0.isClosed && $0.box?.key == key }) { return window }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return nil
    }
}

extension Workspace {
    func landFlip() {
        let key = windowKey
        for url in WindowFlipping.files.removeValue(forKey: key) ?? [] { openFile(url) }
        if let front = WindowFlipping.fronts.removeValue(forKey: key), let tab = tabs.first(where: { $0.chat?.sessionId == front }) { select(tab) }
        addShells(WindowFlipping.shells.removeValue(forKey: key) ?? 0)
    }

    func addShells(_ count: Int) {
        let held = terminals.held
        terminals.held = nil
        defer { terminals.held = held }
        let have = terminals.entries.count
        for _ in have..<max(have, count) { terminals.newShell() }
    }
}

@MainActor private final class Skipped {
    var by: Duration = .zero
}

extension StoryID.Boxes {
    package static let toBox = StoryID(.titlebar, "boxes.switch.box")
}

extension Workspace {
    package static func storyFlipRig(
        root: URL, working: @escaping @MainActor (String) -> Bool, flushed: @escaping @MainActor () -> Void, brought: @escaping @MainActor (String) -> Void,
        sent: @escaping @MainActor (_ title: String, _ boxChat: String?) -> String, resumedHere: @escaping @MainActor (_ title: String, _ session: String) -> Void,
        resumedThere: @escaping @MainActor (String) -> Void, fault: @escaping @MainActor (String) -> String? = { _ in nil }
    ) -> (restore: @MainActor () -> Void, later: @MainActor () -> Void) {
        let saved = (WindowFlipping.journal, WindowFlipping.busy, WindowFlipping.steps)
        let (landed, now, active) = (resumeLanded, SideFlips.shared.now, SyncPairList.shared.activeHere)
        SyncPairList.shared.activeHere = { _ in false }
        let store = MovedChats(root: root)
        ChatPlaces.shared.use(store)
        WindowFlipping.journal = WindowFlips(root: root)
        WindowFlipping.busy = { working($0.title) }
        let sides = StorySides()
        var steps = FlipSteps.live
        steps.side = { connection, phase, flip in
            let answer = sides.answer(phase, flip, connection: connection, working: working)
            guard phase == .commit, let lost = fault("commit") else { return answer }
            return MoveResult(id: answer.id, ok: false, code: .busy, message: lost)
        }
        steps.settle = { _, _, _ in
            if let why = fault("settle") { return why }
            flushed()
            return nil
        }
        steps.stageHere = { _, flip, at in
            let chat = flip.chats[at]
            let info = MoveInfo(moveId: flip.moveId(at), chatId: chat.from, provider: chat.provider, sessionId: UUID().uuidString.lowercased(), folders: [], root: "", files: [], gen: chat.gen, title: chat.title)
            return .success(ChatMoves.Staged(info: info, chatId: chat.from, gen: chat.gen, boxFolder: flip.box, macFolder: flip.mac, ready: root, files: []))
        }
        steps.installHere = { connection, staged in
            if let why = fault("install " + (staged.info.title ?? "")) { return .failure(MoveFailure(why)) }
            brought(staged.chatId)
            let session = UUID().uuidString.lowercased()
            store.keep(MovedChat(alias: connection.alias, boxChat: staged.chatId, boxFolder: staged.boxFolder, macFolder: staged.macFolder, provider: staged.info.provider, session: session, gen: 1, title: staged.info.title))
            return .success(FlipLanded(session: session, title: staged.info.title, settings: nil))
        }
        steps.unstageHere = { _, _, _ in }
        steps.stageThere = { _, _, _ in .success(()) }
        steps.finishThere = { _, flip, at, _ in
            let chat = flip.chats[at]
            let was = store.session(chat.from)
            store.forget(session: chat.from)
            return .success(sent(chat.title, was?.boxChat))
        }
        steps.unstageThere = { _, _, _ in }
        steps.resumeThere = { _, id, _, _ in
            resumedThere(id)
            return true
        }
        steps.reclaimThere = { _, _, _ in true }
        steps.room = { _, _, _ in nil }
        WindowFlipping.steps = steps
        resumeLanded = { chat, text in
            resumedHere(chat.title, chat.sessionId ?? "")
            return landed(chat, text)
        }
        let skipped = Skipped()
        SideFlips.shared.now = { now() + skipped.by }
        return (
            {
                (WindowFlipping.journal, WindowFlipping.busy, WindowFlipping.steps) = saved
                (resumeLanded, SideFlips.shared.now, SyncPairList.shared.activeHere) = (landed, now, active)
                ChatPlaces.shared.use(.shared)
            },
            { skipped.by += SideFlips.gap }
        )
    }

    package var storyOnBox: Bool { box != nil }

    package static func storyRecover() { WindowFlipping.recover() }

    package static func storyFlipLine(mac: URL) -> String? {
        let key = LocalCopy.localFolder(mac.path) ?? mac.path
        return (SideFlips.shared.lines[key] ?? "-") + (SideFlips.shared.flipping.contains(key) ? " · flipping" : "")
    }

    package static func storyFlipPending(mac: URL) -> Bool { WindowFlipping.journal.flip(mac: LocalCopy.localFolder(mac.path) ?? mac.path) != nil }
}

@MainActor private final class StorySides {
    var side = WindowSide()

    func answer(_ phase: SidePhase, _ flip: WindowFlip, connection: HostConnection, working: (String) -> Bool) -> MoveResult {
        switch phase {
        case .get: break
        case .prepare:
            let busy = flip.chats.filter { working($0.title) }.map(\.from)
            side.pending = WindowSide.Pending(op: flip.id, to: flip.way == .toMac ? "mac" : WindowSide.box, at: 0, interrupted: busy)
        case .commit:
            if let pending = side.pending { side = WindowSide(host: pending.to, gen: side.gen + 1, op: flip.id) }
        case .abort:
            side.pending = nil
        }
        var result = MoveResult(id: "story", ok: true)
        result.side = side
        result.chats = flip.way == .toMac ? flip.chats.map(\.from) : []
        return result
    }
}
