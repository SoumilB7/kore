import AppKit
import Foundation
import HostClient
import KoreCore
import LinkProtocol
import Observation
import src

@MainActor @Observable
final class MoveSheet: Identifiable {
    enum Way: Equatable { case bring, back }

    enum Busy: Equatable { case stopFirst, waitFirst }

    enum Sync: Equatable {
        case checking
        case settled
        case pending(Int)
        case noPair
        case failed(String)
    }

    let id = UUID()
    let way: Way
    let alias: String
    let title: String
    @ObservationIgnored weak var chat: Chat?
    var busy: Busy?
    var sync: Sync = .checking
    var folder: String?
    var line: String?
    var ask: (question: String, start: HostSync.Start, mac: URL)?
    var moving = false
    var waiting = false

    @ObservationIgnored var onGo: () -> Void = {}
    @ObservationIgnored var onPair: () -> Void = {}
    @ObservationIgnored var onAnswer: () -> Void = {}
    @ObservationIgnored var onClose: () -> Void = {}
    @ObservationIgnored var checks: Task<Void, Never>?
    @ObservationIgnored var ownSync: HostSync?
    @ObservationIgnored var holds: HostConnection?

    func finish() {
        checks?.cancel()
        checks = nil
        ownSync?.stop()
        ownSync = nil
        holds?.release()
        holds = nil
        onGo = {}
        onPair = {}
        onAnswer = {}
        onClose = {}
    }

    init(way: Way, alias: String, title: String, chat: Chat?) {
        self.way = way
        self.alias = alias
        self.title = title
        self.chat = chat
    }

    var heading: String { way == .bring ? "Bring “\(title)” to this Mac" : "Send “\(title)” back to \(NodeNames.name(alias))" }

    var working: Bool { running?() ?? (chat?.isWorking == true) }
    @ObservationIgnored var running: (() -> Bool)?

    var idleLine: String {
        guard working else { return "Chat is idle" }
        switch busy {
        case .stopFirst: return "Stops its turn, then moves"
        case .waitFirst: return waiting ? "Moves when it finishes…" : "Moves when it finishes"
        case nil: return "Chat is working"
        }
    }

    var syncLine: String {
        switch sync {
        case .checking: return "Checking the folder's sync…"
        case .settled: return "Folder is in sync"
        case .pending(let n): return n > 0 ? "\(n) change\(n == 1 ? "" : "s") still syncing…" : "Changes still syncing…"
        case .noPair: return "No synced folder on this Mac"
        case .failed(let why): return why
        }
    }

    var folderLine: String? {
        guard let folder else { return nil }
        return (way == .bring ? "Local folder: " : "Folder on \(NodeNames.name(alias)): ") + folder
    }

    var button: String { way == .bring ? "Bring here" : "Send back" }

    var ready: Bool { !moving && !waiting && line == nil && sync == .settled && folder != nil && (!working || busy != nil) }

    func fail(_ line: String) {
        moving = false
        waiting = false
        self.line = line
    }
}

@MainActor
enum ChatMoving {
    static var engine: (HostConnection) -> ChatMoves? = { connection in
        SyncBox.box(connection).map { ChatMoves(connection: connection, box: $0) }
    }
    static var places: ChatPlaces { .shared }
    static var openBox: (BoxPlace, String?) -> Void = { place, chat in AppModel.shared?.openBox(place, chat: chat) }
    static var openLocal: (URL) -> Void = { folder in AppModel.shared?.openFolder(folder) }

    static func canBring(_ tab: ChatTab, in workspace: Workspace) -> Bool {
        guard workspace.box != nil, tab.agent == nil, let chat = tab.chat, let services = chat.services as? BoxChatServices else { return false }
        return services.chatId != nil && places.replica(chat) == nil
    }

    static func held(_ tab: ChatTab) -> MovedChat? {
        guard tab.agent == nil, let chat = tab.chat else { return nil }
        if let services = chat.services as? BoxChatServices, let id = services.chatId {
            return places.moved(alias: services.connection.alias, chatId: id)
        }
        return places.moved(chat)
    }

    static func menuItems(_ tab: ChatTab, in workspace: Workspace) -> [OptionItem] {
        if canBring(tab, in: workspace) { return [OptionItem("Bring to this Mac") { bring(tab, in: workspace) }] }
        if let moved = held(tab) { return [OptionItem("Send back to \(NodeNames.name(moved.alias))") { sendBack(moved, from: workspace) }] }
        return []
    }

    static func bring(_ tab: ChatTab, in workspace: Workspace) {
        guard let box = workspace.box, let chat = tab.chat, let services = chat.services as? BoxChatServices, let chatId = services.chatId else { return }
        let sheet = MoveSheet(way: .bring, alias: box.alias, title: chat.title, chat: chat)
        let connection = box.connection
        sheet.onClose = { [weak workspace, weak sheet] in
            guard let sheet else { return }
            if workspace?.moveSheet === sheet { workspace?.moveSheet = nil }
            sheet.finish()
        }
        workspace.moveSheet = sheet
        guard connection.isOnline else { return sheet.fail("Can't reach \(NodeNames.name(box.alias)) · the chat stays there") }
        guard connection.moves else { return sheet.fail("Update kore-host on \(NodeNames.name(box.alias)) to move chats") }
        func check() {
            sheet.checks?.cancel()
            guard let pair = pair(alias: box.alias, boxFolder: box.folder) else {
                sheet.sync = .noPair
                sheet.folder = nil
                return
            }
            sheet.folder = ChatMoves.macFolder(box.folder, pair: pair).map { SyncPairs.shown(mac: $0) }
            if box.sync == nil { box.followPair() }
            sheet.checks = Task { [weak box] in await settle(sheet, connection: connection, folder: pair.box) { box?.sync } }
        }
        sheet.onPair = { startPairing(sheet, alias: box.alias, boxFolder: box.folder, link: connection, then: check) }
        sheet.onAnswer = {
            guard let ask = sheet.ask else { return }
            sheet.ask = nil
            SyncPairList.shared.pair(mac: ask.mac, alias: box.alias, box: box.folder)
            BoxBinding.pairsChanged()
            check()
        }
        sheet.onGo = {
            guard sheet.ready, let pair = pair(alias: box.alias, boxFolder: box.folder) else { return }
            Task {
                guard await turnEnds(sheet) else { return }
                sheet.moving = true
                let stop = sheet.working && sheet.busy == .stopFirst
                guard let moves = engine(connection) else { return sheet.fail("\(NodeNames.name(box.alias)) isn't an SSH alias Kore can use") }
                switch await release(moves, alias: box.alias, chatId: chatId, boxFolder: box.folder, pair: pair, stop: stop) {
                case .failure(let failure):
                    sheet.fail(failure.line)
                case .success(let brought):
                    sheet.onClose()
                    land(brought)
                }
            }
        }
        check()
    }

    static func pair(alias: String, boxFolder: String) -> SyncPair? { pairs(alias, boxFolder) }

    static var pairs: (String, String) -> SyncPair? = { alias, boxFolder in
        SyncPairList.shared.pair(alias: alias, box: boxFolder) ?? SyncPairList.shared.around(alias: alias, box: boxFolder)
    }
    static var makeSync: (SyncPair, HostConnection) -> HostSync? = { pair, connection in HostSync(pair: pair, connection: connection) }

    static func release(_ moves: ChatMoves, alias: String, chatId: String, boxFolder: String, pair: SyncPair, stop: Bool)
        async -> Result<ChatMoves.Brought, MoveFailure>
    {
        guard let mac = ChatMoves.macFolder(boxFolder, pair: pair) else { return .failure(MoveFailure("No folder pair")) }
        return await release(moves, alias: alias, chatId: chatId, boxFolder: boxFolder, macFolder: mac, stop: stop)
    }

    static func release(_ moves: ChatMoves, alias: String, chatId: String, boxFolder: String, macFolder: String, stop: Bool)
        async -> Result<ChatMoves.Brought, MoveFailure>
    {
        let known = places.gen(alias, chatId)
        var result = await moves.bring(chatId: chatId, gen: known, boxFolder: boxFolder, macFolder: macFolder, stop: stop)
        for gen in (known + 1)...(known + 8) {
            guard case .failure(let failure) = result, failure.code == .staleGen else { break }
            result = await moves.bring(chatId: chatId, gen: gen, boxFolder: boxFolder, macFolder: macFolder, stop: stop)
        }
        if case .success(let brought) = result { places.noteGen(alias, chatId, brought.moved.gen) }
        return result
    }

    static func land(_ brought: ChatMoves.Brought) {
        land(brought.moved, title: brought.title, settings: brought.settings, whole: brought.whole)
    }

    static func land(_ moved: MovedChat, title: String?, settings: ChatSettings, whole: Bool) {
        guard let provider = Registry.provider(moved.provider) else { return }
        var settings = settings
        if settings.reminder == nil, let kept = BoxReminders.kept(alias: moved.alias, id: moved.boxChat) { settings.reminder = LinkReminder(kept) }
        BoxReminders.put(nil, alias: moved.alias, id: moved.boxChat)
        let session = SessionSummary(id: moved.session, agent: provider.historyAgent, title: title ?? moved.title ?? "", updated: .now)
        let landing = ChatLanding(session: session, alias: moved.alias, settings: settings, whole: whole)
        let folder = AppModel.canonical(URL(fileURLWithPath: moved.macFolder))
        if let workspace = Workspace.local(folder) {
            workspace.land(landing)
        } else {
            Workspace.pendingLandings[folder.standardizedFileURL.path, default: []].append(landing)
        }
        openLocal(folder)
    }

    static func sendBack(_ moved: MovedChat, from workspace: Workspace) {
        let local = Workspace.localTab(session: moved.session)
        let title = local?.1.chat?.title ?? moved.title ?? "Chat"
        let sheet = MoveSheet(way: .back, alias: moved.alias, title: title, chat: local?.1.chat)
        let connection = BoxBinding.connection(moved.alias)
        connection.retain()
        sheet.holds = connection
        sheet.onClose = { [weak workspace, weak sheet] in
            guard let sheet else { return }
            if workspace?.moveSheet === sheet { workspace?.moveSheet = nil }
            sheet.finish()
        }
        workspace.moveSheet = sheet
        guard let pair = pair(alias: moved.alias, boxFolder: moved.boxFolder) else {
            sheet.sync = .noPair
            return sheet.fail("\(SyncPairs.shown(mac: moved.macFolder)) no longer syncs with \(NodeNames.name(moved.alias))")
        }
        sheet.folder = moved.boxFolder
        let running = SyncPairList.shared.live[pair.mac].flatMap { $0.isRunning && $0.pair.sameFolders(pair) ? $0 : nil }
            ?? Workspace.all.allObjects.first { !$0.isClosed && $0.box?.alias == moved.alias && $0.box?.sync?.pair == pair }?.box?.sync
        sheet.checks = Task {
            guard await online(connection) else { return sheet.fail("Can't reach \(NodeNames.name(moved.alias)) · the chat stays here") }
            guard connection.moves else { return sheet.fail("Update kore-host on \(NodeNames.name(moved.alias)) to move chats") }
            var sync = running
            if sync == nil, let made = makeSync(pair, connection) {
                made.start()
                sheet.ownSync = made
                sync = made
            }
            let held = sync
            await settle(sheet, connection: connection, folder: pair.box) { held }
        }
        sheet.onGo = {
            guard sheet.ready else { return }
            Task {
                guard await turnEnds(sheet) else { return }
                sheet.moving = true
                guard let moves = engine(connection) else { return sheet.fail("\(NodeNames.name(moved.alias)) isn't an SSH alias Kore can use") }
                let shown = Workspace.localTab(session: moved.session)
                let chat = shown?.1.chat
                let title = chat?.title ?? moved.title
                let carried: ChatSettings
                if let chat { carried = ChatSettings(of: chat, draft: true) } else { carried = await ChatPasting.kept(provider: moved.provider, session: moved.session, folder: moved.macFolder) }
                if let (window, tab) = shown {
                    chat?.stop()
                    window.close(tab, remember: false)
                    // Give the exiting CLI time to flush its last transcript writes before copying the session.
                    try? await Task.sleep(for: .milliseconds(300))
                }
                let mirrored = ChatMirrors.shared.count(moved)
                let result = await moves.sendBack(moved, title: title, settings: carried, mirrored: mirrored)
                switch result {
                case .failure(var failure):
                    if failure.code == .staleGen { failure.line = "\(NodeNames.name(moved.alias)) has newer changes to this chat · kept here" }
                    if let window = shown?.0 ?? Workspace.local(URL(fileURLWithPath: moved.macFolder)), shown != nil,
                        let provider = Registry.provider(moved.provider)
                    {
                        window.open(SessionSummary(id: moved.session, agent: provider.historyAgent, title: title ?? "", updated: .now))
                    }
                    sheet.fail(failure.line)
                case .success(let back):
                    places.noteGen(moved.alias, back.chatId, moved.gen + 1)
                    if back.chatId != moved.boxChat {
                        places.leaveNote(moved.alias, back.chatId, "Came back as a new chat · \(NodeNames.name(moved.alias))'s copy had changed")
                    }
                    sheet.onClose()
                    places.carried(
                        alias: moved.alias, chatId: back.chatId, tier: back.settings.arsenal, whole: true, notes: back.notes,
                        context: back.settings.contextReading, reminder: back.settings.reminder ?? carried.reminder)
                    returned(alias: moved.alias, boxFolder: moved.boxFolder, chatId: back.chatId)
                }
            }
        }
    }

    static func returned(alias: String, boxFolder: String, chatId: String, after anchor: ChatTab? = nil) {
        let place = BoxPlace(alias: alias, folder: boxFolder)
        if let box = Workspace.all.allObjects.first(where: { !$0.isClosed && $0.box?.key == BoxBinding.key(place) })?.box {
            box.show(chatId, after: anchor)
        }
        openBox(place, chatId)
    }

    static func online(_ connection: HostConnection) async -> Bool {
        for _ in 0..<40 {
            if connection.isOnline { return true }
            if case .refused = connection.phase { return false }
            try? await Task.sleep(for: .milliseconds(250))
            if Task.isCancelled { return false }
        }
        return connection.isOnline
    }

    static func settle(_ sheet: MoveSheet, connection: HostConnection, folder: String, sync: @escaping () -> HostSync?) async {
        sheet.sync = .checking
        guard let moves = engine(connection) else { return sheet.sync = .failed("\(NodeNames.name(sheet.alias)) isn't an SSH alias Kore can use") }
        while !Task.isCancelled {
            let settled = await moves.flush(folder: folder, sync: sync(), refused: { sheet.sync = .failed($0) }) { left in
                if !Task.isCancelled, left > 0 || sheet.sync != .checking { sheet.sync = .pending(left) }
            }
            guard !Task.isCancelled else { return }
            if settled {
                sheet.sync = .settled
                return
            }
            if sheet.sync == .checking { sheet.sync = .pending(0) }
            try? await Task.sleep(for: .seconds(1))
        }
    }

    static func turnEnds(_ sheet: MoveSheet) async -> Bool {
        guard sheet.working else { return true }
        if sheet.busy == .stopFirst, sheet.way == .bring { return true }
        if sheet.busy == .stopFirst { sheet.chat?.stop() }
        sheet.waiting = true
        while sheet.working {
            try? await Task.sleep(for: .milliseconds(250))
            if Task.isCancelled { return false }
        }
        sheet.waiting = false
        return true
    }

    static func startPairing(_ sheet: MoveSheet, alias: String, boxFolder: String, link: HostConnection? = nil, then: @escaping () -> Void) {
        guard let mac = AppModel.shared?.chooseFolder(prompt: "Sync", message: "Sync \(BoxFolder.lastPart(boxFolder)) on \(NodeNames.name(alias)) with a folder on this Mac")
        else { return }
        let pairs = SyncPairList.shared
        if let why = pairs.refusal(mac: mac, alias: alias, box: boxFolder) { return sheet.sync = .failed(why) }
        guard let ssh = link.flatMap(SyncBox.box) ?? SyncBox.ssh(alias) else {
            return sheet.sync = .failed("\(NodeNames.name(alias)) has no way to copy files yet: no KoreNet link, no SSH alias")
        }
        sheet.sync = .checking
        Task {
            switch await pairs.check(mac: mac, alias: alias, box: boxFolder, via: ssh, link: link) {
            case .go:
                pairs.pair(mac: mac, alias: alias, box: boxFolder)
                BoxBinding.pairsChanged()
                then()
            case .ask(let question, let start): sheet.ask = (question, start, mac)
            case .refuse(let why): sheet.sync = .failed(why)
            }
        }
    }
}
