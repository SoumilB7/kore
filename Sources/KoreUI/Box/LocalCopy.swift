import AppKit
import HostClient
import KoreCore
import KoreModel
import LinkProtocol
import src
import SwiftUI

struct LocalCopyRecord: Codable, Equatable {
    struct Away: Codable, Equatable {
        var id: String
        var provider: String
        var title: String
    }

    var alias: String
    var box: String
    var mac: String
    var chats: [Away] = []
    var groups: KeptTabGroups?
    var closed: [String] = []
    var started: [String] = []

    var shown: [Away] { chats.filter { !closed.contains($0.id) } }

    static func of(
        alias: String, box: String, mac: String, tabs: [(id: UUID, chat: String?, provider: String?, title: String)], groups: TabGroups
    ) -> LocalCopyRecord {
        var seen: Set<String> = []
        let chats = tabs.compactMap { tab -> Away? in
            guard let id = tab.chat, let provider = tab.provider, seen.insert(id).inserted else { return nil }
            return Away(id: id, provider: provider, title: tab.title)
        }
        let kept = KeptTabGroups(groups, tabs: tabs.map { ($0.id, $0.chat) })
        return LocalCopyRecord(alias: alias, box: box, mac: mac, chats: chats, groups: kept.isEmpty ? nil : kept)
    }
}

@MainActor
enum LocalCopies {
    static let key = "localCopies"

    static func all(_ defaults: UserDefaults = .standard) -> [LocalCopyRecord] {
        guard let data = defaults.data(forKey: key) else { return [] }
        return (try? JSONDecoder().decode([LocalCopyRecord].self, from: data)) ?? []
    }

    static func record(mac: String, _ defaults: UserDefaults = .standard) -> LocalCopyRecord? { all(defaults).first { $0.mac == mac } }

    static func save(_ record: LocalCopyRecord, _ defaults: UserDefaults = .standard) {
        store(all(defaults).filter { $0.mac != record.mac } + [record], defaults)
    }

    static func drop(mac: String, _ defaults: UserDefaults = .standard) { store(all(defaults).filter { $0.mac != mac }, defaults) }

    private static func store(_ records: [LocalCopyRecord], _ defaults: UserDefaults) {
        if records.isEmpty { defaults.removeObject(forKey: key) } else { defaults.set(try? JSONEncoder().encode(records), forKey: key) }
    }
}

@MainActor @Observable
final class LocalCopy {
    private(set) var record: LocalCopyRecord
    private(set) var line: String?
    private(set) var resyncing = false
    @ObservationIgnored let binding: BoxBinding
    @ObservationIgnored private var before: Set<ObjectIdentifier> = []
    @ObservationIgnored private var ended = false

    static var openLocal: @MainActor (URL) -> Void = { AppModel.shared?.openFolder($0) }
    static var flush: @MainActor (SyncPair, HostConnection) async -> (ok: Bool, sync: HostSync?) = { pair, connection in
        guard let sync = SyncPairList.shared.acquire(pair, connection: connection) else { return (false, nil) }
        return (await ChatMoving.engine(connection)?.flush(folder: pair.box, sync: sync) ?? false, sync)
    }
    static var send: @MainActor (Chat, LocalCopyRecord) async -> Result<String, MoveFailure> = { chat, record in await move(chat, record) }
    static var frames: [String: NSRect] = [:]
    static var files: [String: [URL]] = [:]
    static var fronts: [String: String] = [:]
    private static var handoffs: [String: HostSync] = [:]

    init(record: LocalCopyRecord) {
        self.record = record
        binding = BoxBinding(alias: record.alias, folder: record.box)
        binding.connection.retain(.window)
    }

    var connection: HostConnection { binding.connection }
    var name: String { NodeNames.name(record.alias) }
    var back: Bool { connection.isOnline }
    var place: BoxPlace { BoxPlace(alias: record.alias, folder: record.box) }

    static func cue(name: String, back: Bool, resyncing: Bool, line: String?) -> (lead: String, action: String?) {
        if resyncing { return ("Resyncing with \(name)…", nil) }
        if let line { return (line, back ? "Resync" : nil) }
        return back ? ("\(name) is back", "Resync") : ("\(name) can't be reached · local copy", nil)
    }

    var cue: (lead: String, action: String?) { Self.cue(name: name, back: back, resyncing: resyncing, line: line) }

    func end() {
        guard !ended else { return }
        ended = true
        binding.connection.release(.window)
    }

    func seed(_ tabs: [ChatTab]) { before = Set(tabs.compactMap { $0.chat.map(ObjectIdentifier.init) }) }

    func isAway(_ id: String) -> Bool { record.chats.contains { $0.id == id } }

    func closedAway(_ id: String) {
        guard isAway(id), !record.closed.contains(id) else { return }
        record.closed.append(id)
        LocalCopies.save(record)
    }

    func started(_ tabs: [ChatTab]) -> [ChatTab] { Self.started(tabs, before: before, kept: record.started) }

    static func started(_ tabs: [ChatTab], before: Set<ObjectIdentifier>, kept: [String]) -> [ChatTab] {
        tabs.filter { tab in
            guard tab.agent == nil, let chat = tab.chat, !(chat.services is BoxChatServices), chat.hasConversation else { return false }
            return (!chat.resumed && !before.contains(ObjectIdentifier(chat))) || chat.sessionId.map(kept.contains) == true
        }
    }

    func keepStarted(_ tabs: [ChatTab]) {
        let sessions = started(tabs).compactMap { $0.chat?.sessionId }.filter { !record.started.contains($0) }
        guard !sessions.isEmpty else { return }
        record.started += sessions
        LocalCopies.save(record)
    }

    static func pair(alias: String, box: String) -> (pair: SyncPair, mac: String)? {
        let pairs = SyncPairList.shared
        guard let pair = pairs.pair(alias: alias, box: box) ?? pairs.around(alias: alias, box: box),
            let mac = ChatMoves.macFolder(box, pair: pair)
        else { return nil }
        return (pair, mac)
    }

    static func localFolder(_ mac: String) -> String? {
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: mac, isDirectory: &isDir), isDir.boolValue else { return nil }
        return AppModel.canonical(URL(fileURLWithPath: mac, isDirectory: true)).standardizedFileURL.path
    }

    static func continuable(alias: String, box: String) -> String? { pair(alias: alias, box: box).flatMap { localFolder($0.mac) } }

    static func continueOn(_ box: BoxBinding) {
        guard let workspace = box.workspace, let mac = continuable(alias: box.alias, box: box.folder) else { return }
        if LocalCopies.record(mac: mac) != nil { return openLocal(URL(fileURLWithPath: mac, isDirectory: true)) }
        let tabs = workspace.tabs.filter { $0.agent == nil && $0.board == nil }
        let record = LocalCopyRecord.of(
            alias: box.alias, box: box.folder, mac: mac,
            tabs: tabs.map { tab in
                let services = tab.chat?.services as? BoxChatServices
                return (tab.id, services?.creating == false ? services?.chatId : nil, tab.chat?.provider.id, tab.title)
            }, groups: workspace.tabGroups)
        LocalCopies.save(record)
        let url = URL(fileURLWithPath: mac, isDirectory: true)
        let key = url.standardizedFileURL.path
        if let frame = workspace.window?.frame { frames[key] = frame }
        files[key] = tabs.compactMap { $0.file?.box?.path }.compactMap { path in
            ChatMoves.macFolder(path, pair: SyncPair(mac: mac, alias: box.alias, box: box.folder)).map { URL(fileURLWithPath: $0) }
        }
        fronts[key] = Workspace.boxChatId(workspace.activeTab.chat)
        Workspace.local(url)?.adoptLocalCopy()
        openLocal(url)
        workspace.window?.close()
    }

    func resync(_ workspace: Workspace) {
        guard !resyncing, SideFlips.shared.begin(record.mac) else { return }
        resyncing = true
        line = nil
        Task { @MainActor in
            await runResync(workspace)
            resyncing = false
            SideFlips.shared.end(record.mac, switched: true)
        }
    }

    private func runResync(_ workspace: Workspace) async {
        guard await ChatMoving.online(connection) else { return line = "Can't reach \(name) · nothing changed" }
        guard let (pair, _) = Self.pair(alias: record.alias, box: record.box) else {
            return line = "\(SyncPairs.shown(mac: record.mac)) no longer syncs with \(name)"
        }
        let (ok, sync) = await Self.flush(pair, connection)
        guard ok else {
            line = sync?.notice ?? "\(name) is still syncing · nothing moved"
            if let sync { SyncPairList.shared.relinquish(sync) }
            return
        }
        var moved: [String] = []
        for tab in started(workspace.tabs) {
            guard let chat = tab.chat, let session = chat.sessionId else { continue }
            let resume = WindowFlipping.busy(chat), asked = chat.approvals.ask != nil
            chat.stop()
            workspace.close(tab, remember: false)
            await chat.exited()
            switch await Self.send(chat, record) {
            case .success(let id):
                moved.append(id)
                if resume { _ = await WindowFlipping.steps.resumeThere(connection, id, UUID().uuidString.lowercased(), asked ? WindowFlipping.reask : "Continue") }
                record.started.removeAll { $0 == session }
            case .failure(let failure):
                workspace.open(SessionSummary(id: session, agent: chat.provider.historyAgent, title: chat.title, updated: .now))
                line = failure.line
                LocalCopies.save(record)
                if let sync { SyncPairList.shared.relinquish(sync) }
                return
            }
        }
        LocalCopies.drop(mac: record.mac)
        let place = place, key = BoxBinding.key(place)
        if let sync { Self.hand(sync, to: key) }
        if let frame = workspace.window?.frame { Self.frames[key] = frame }
        workspace.endLocalCopy()
        if moved.isEmpty { ChatMoving.openBox(place, nil) }
        for id in moved { ChatMoving.returned(alias: place.alias, boxFolder: place.folder ?? record.box, chatId: id) }
        workspace.window?.close()
    }

    private static func move(_ chat: Chat, _ record: LocalCopyRecord) async -> Result<String, MoveFailure> {
        let connection = BoxBinding.connection(record.alias)
        let name = NodeNames.name(record.alias)
        guard connection.moves else { return .failure(MoveFailure("Update kore-host on \(name) to move chats")) }
        guard let moves = ChatMoving.engine(connection), let session = chat.sessionId else {
            return .failure(MoveFailure("\(name) isn't an SSH alias Kore can use"))
        }
        let settings = ChatSettings(of: chat, draft: true)
        switch await moves.send(session: session, provider: chat.provider.id, from: record.mac, to: record.box, title: chat.title, settings: settings) {
        case .failure(let failure): return .failure(failure)
        case .success(let back):
            ChatPlaces.shared.noteGen(record.alias, back.chatId, 1)
            ChatPlaces.shared.carried(
                alias: record.alias, chatId: back.chatId, tier: back.settings.arsenal, whole: true, notes: back.notes,
                context: back.settings.contextReading, reminder: back.settings.reminder ?? settings.reminder)
            return .success(back.chatId)
        }
    }

    private static func hand(_ sync: HostSync, to key: String) {
        if let old = handoffs.updateValue(sync, forKey: key) { SyncPairList.shared.relinquish(old) }
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(30))
            if let left = handoffs[key], left === sync {
                handoffs[key] = nil
                SyncPairList.shared.relinquish(left)
            }
        }
    }

    static func takeSync(_ key: String, _ pair: SyncPair) -> HostSync? {
        guard let sync = handoffs.removeValue(forKey: key) else { return nil }
        if sync.isRunning, sync.pair.sameFolders(pair) { return sync }
        SyncPairList.shared.relinquish(sync)
        return nil
    }
}

extension Workspace {
    func adoptLocalCopy() {
        let key = folder.standardizedFileURL.path
        guard box == nil, !isClosed, localCopy == nil, let record = LocalCopies.record(mac: key) else { return }
        let copy = LocalCopy(record: record)
        copy.seed(tabs)
        localCopy = copy
        let shown = Set(tabs.compactMap { Self.boxChatId($0.chat) })
        let away = record.shown.filter { !shown.contains($0.id) }.compactMap { chat -> ChatTab? in
            guard let provider = Registry.provider(chat.provider) else { return nil }
            let tab = ChatTab()
            tab.chat = copy.binding.awayChat(provider, id: chat.id, title: chat.title)
            return tab
        }
        if !away.isEmpty {
            if tabs.count == 1, tabs[0].isEmpty { tabs = away } else { tabs = away + tabs }
            if let kept = record.groups {
                var taken: Set<String> = []
                _ = tabGroups.adopt(kept, tabs: away.map { ($0.id, Self.boxChatId($0.chat)) }, taken: &taken)
            }
        }
        for url in LocalCopy.files.removeValue(forKey: key) ?? [] { openFile(url) }
        if let front = LocalCopy.fronts.removeValue(forKey: key), let tab = tabs.first(where: { Self.boxChatId($0.chat) == front }) { select(tab) }
    }

    func endLocalCopy() {
        guard let copy = localCopy else { return }
        localCopy = nil
        copy.end()
    }

    func placeFromLocalCopy(_ window: NSWindow) {
        guard let frame = LocalCopy.frames.removeValue(forKey: windowKey) else { return }
        window.setFrame(frame, display: true)
    }
}

extension BoxBinding {
    func awayChat(_ provider: Provider, id: String, title: String) -> Chat {
        let chat = mirrorChat(provider, id: id, title: title)
        (chat.services as? BoxChatServices)?.away = true
        return chat
    }
}

struct LocalCopyCue: View {
    let copy: LocalCopy
    let workspace: Workspace

    var body: some View {
        let cue = copy.cue
        Text(cue.lead).foregroundStyle(Theme.tertiary)
        .font(Chrome.label)
        .lineLimit(1)
        .tip("\(copy.name) · \(copy.record.box)")
        .layoutPriority(-1)
        .storyID(StoryID.Boxes.localCopy)
    }
}

extension StoryID.Boxes {
    package static let offlineLocal = offline.part(.continue)
    static let localCopy = StoryID(.titlebar, "boxes.localcopy")
    package static let resync = StoryID(.titlebar, "boxes.localcopy.resync")
}

extension Workspace {
    package var storyLocalCopy: (chats: [String], closed: [String])? { localCopy.map { ($0.record.chats.map(\.id), $0.record.closed) } }
    package func storyClose(_ tab: ChatTab) { close(tab) }
    package var storyAway: [String: Bool] {
        Dictionary(tabs.compactMap { tab in tab.chat.flatMap { ChatPlaces.shared.replica($0)?.away }.map { (tab.title, $0) } }) { a, _ in a }
    }
    package var storyLocalCue: String? { localCopy.map { [$0.cue.lead, $0.cue.action].compactMap(\.self).joined(separator: " · ") } }
    package static func storyLocalCopyKept(mac: String) -> Bool { LocalCopies.record(mac: mac) != nil }

    package static func storyLocalCopyRig(alias: String, flushed: @escaping @MainActor () -> Void, sent: @escaping @MainActor (Chat) -> String) -> @MainActor () -> Void {
        let (flush, send) = (LocalCopy.flush, LocalCopy.send)
        LocalCopy.flush = { _, _ in
            flushed()
            return (true, nil)
        }
        LocalCopy.send = { chat, _ in .success(sent(chat)) }
        return {
            (LocalCopy.flush, LocalCopy.send) = (flush, send)
            for record in LocalCopies.all() where record.alias == alias { LocalCopies.drop(mac: record.mac) }
        }
    }
}

struct TitlebarPairCue: View {
    let workspace: Workspace

    var body: some View {
        if let copy = workspace.localCopy {
            LocalCopyCue(copy: copy, workspace: workspace)
        } else if let paired = workspace.paired {
            HStack(spacing: Space.xs) {
                PairedBoxCue(paired: paired)
                if let mac = LocalCopy.localFolder(workspace.folder.path) { SideLine(mac: mac, sync: SyncPairList.shared.live[mac]) }
            }
        } else if let box = workspace.box, let mac = LocalCopy.continuable(alias: box.alias, box: box.folder) {
            SideLine(mac: mac, sync: box.sync)
        }
    }
}
