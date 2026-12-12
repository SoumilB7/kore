import AppKit
import HostClient
import KoreCore
import LinkProtocol
import src
import SwiftUI

@MainActor @Observable
final class PairedBox {
    let alias: String
    let folder: String
    private var saved: [ChatMeta] = []
    @ObservationIgnored private weak var live: HostConnection?
    private var linkTurn = 0
    @ObservationIgnored private var held: HostConnection?
    @ObservationIgnored private let cacheRoot: URL

    static var pairFor: @MainActor (URL) -> SyncPair? = { SyncPairs.pair(mac: $0.standardizedFileURL.path) }
    static var openBox: @MainActor (BoxPlace, String?) -> Void = { AppModel.shared?.openBox($0, chat: $1) }
    static var patience: Duration = .seconds(10)

    init(alias: String, folder: String, cacheRoot: URL = HostCache.root()) {
        self.alias = alias
        self.folder = folder
        self.cacheRoot = cacheRoot
        refresh()
    }

    static func of(_ folder: URL) -> PairedBox? {
        pairFor(folder).map { PairedBox(alias: $0.alias, folder: $0.box) }
    }

    var place: BoxPlace { BoxPlace(alias: alias, folder: folder) }

    func openWindow() { Self.openBox(place, nil) }

    var chats: [ChatMeta] {
        _ = linkTurn
        return live.map { $0.chats(in: folder) } ?? saved
    }

    var syncsChats: Bool { SyncPairList.shared.pair(alias: alias, box: folder)?.syncsChats == true }

    var syncPaused: Bool {
        guard let pair = SyncPairList.shared.pair(alias: alias, box: folder), let sync = SyncPairList.shared.live[pair.mac], sync.isRunning else { return false }
        return sync.notice?.hasPrefix("Sync paused") == true || sync.askDeletes != nil
    }

    var line: String? {
        let count = chats.count
        guard count > 0 else { return nil }
        return "\(NodeNames.name(alias)) · \(count) \(count == 1 ? "chat" : "chats") here"
    }

    func refresh() {
        live = held ?? HostConnection.existing(alias)
        if live == nil { saved = HostCache(alias: alias, root: cacheRoot).chats(in: folder) }
        linkTurn += 1
    }

    func hold() {
        guard held == nil else { return }
        let connection = BoxBinding.connection(alias)
        connection.retain(.window)
        held = connection
        refresh()
    }

    func letGo() {
        guard let connection = held else { return }
        held = nil
        connection.release(.window)
        refresh()
    }

    func rows() async -> (rows: [SessionSummary], open: Set<String>) {
        let openRows = chats.compactMap { meta -> SessionSummary? in
            guard let provider = Registry.provider(meta.provider) else { return nil }
            return SessionSummary(id: meta.id, agent: provider.historyAgent, title: meta.title.isEmpty ? "New chat" : meta.title, updated: .now)
        }
        let open = Set(openRows.map(\.id))
        guard let connection = await linked() else { return (openRows, open) }
        let liveOpen = connection.chats(in: folder).compactMap { meta -> SessionSummary? in
            guard let provider = Registry.provider(meta.provider) else { return nil }
            return SessionSummary(id: meta.id, agent: provider.historyAgent, title: meta.title.isEmpty ? "New chat" : meta.title, updated: .now)
        }
        let closed = await connection.closedChats(windowId: connection.windowId(of: folder)).compactMap { session -> SessionSummary? in
            guard let provider = Registry.provider(session.provider) else { return nil }
            return SessionSummary(id: session.id, agent: provider.historyAgent, title: session.title, updated: Date(timeIntervalSince1970: Double(session.updatedAt) / 1000))
        }
        return (liveOpen + closed.filter { !liveOpen.map(\.id).contains($0.id) }, Set(liveOpen.map(\.id)))
    }

    func open(_ row: SessionSummary, isOpen: Bool) async {
        if isOpen { return Self.openBox(place, row.id) }
        let connection = BoxBinding.connection(alias)
        connection.retain()
        defer { connection.release() }
        guard await linked(connection) != nil else { return }
        let chatId: String?
        if connection.keepsHistory {
            let provider = Registry.provider(for: row.agent)
            let args = ControlArgs(windowId: connection.windowId(of: folder), title: row.title, provider: provider.id, sessionId: row.id)
            if case .success(let result) = await connection.history(.historyOpen, args) { chatId = result.chatId } else { chatId = nil }
        } else if case .success(let id) = await connection.reopen(row.id) {
            chatId = id
        } else {
            chatId = nil
        }
        if let chatId { Self.openBox(place, chatId) }
    }

    private func linked(_ connection: HostConnection? = nil) async -> HostConnection? {
        guard let connection = connection ?? held else { return nil }
        let end = ContinuousClock.now + Self.patience
        while ContinuousClock.now < end, !connection.isOnline, connection.phase != .offline {
            if case .refused = connection.phase { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        if live !== connection { refresh() }
        return connection.isOnline ? connection : nil
    }
}

struct PairedBoxCue: View {
    let paired: PairedBox
    @StateObject private var hovered = Local(false)

    var body: some View {
        let name = NodeNames.name(paired.alias)
        let lead = paired.syncPaused ? "\(name) · sync paused" : paired.syncsChats ? nil : paired.line
        if lead != nil || paired.syncsChats {
            Button(action: paired.openWindow) {
                HStack(spacing: Space.xs) {
                    if let lead {
                        Text(lead).foregroundStyle(Theme.tertiary)
                        Text("·").foregroundStyle(Theme.tertiary)
                    }
                    Text(paired.syncsChats ? "Open on \(name)" : "Open").foregroundStyle(hovered.value ? Theme.text : Theme.accent)
                }
                .font(Chrome.label)
                .lineLimit(1)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .storyID(StoryID.Boxes.pairedOpen)
            .onHover { hovered.value = $0 }
            .tip("\(NodeNames.name(paired.alias)) · \(paired.folder)")
            .layoutPriority(-1)
        }
    }
}

extension StoryID.Boxes {
    package static let pairedOpen = StoryID(.titlebar, "boxes.paired.open")
}
