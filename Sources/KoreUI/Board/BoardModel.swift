import Foundation
import KoreModel
import Observation
import src

package enum BoardMetrics {
    package static let chip = Size.Board.chip
    @MainActor package static var tileHeader: CGFloat { Size.Board.tileHeader }
    package static let liveFull = Size.Board.liveFull
}

@MainActor @Observable
package final class BoardModel {
    package private(set) var history: BoardHistory
    package private(set) var chats: [UUID: Chat] = [:]
    package var focused: UUID?
    package var zoomed: UUID?
    private(set) var unseen: Set<UUID> = []
    @ObservationIgnored package var size = CGSize(width: Layout.Window.defaultWidth, height: Layout.Window.defaultHeight)
    @ObservationIgnored var frames: (() -> BoardFrames)?
    @ObservationIgnored package var origin = CGPoint.zero
    package private(set) var incoming: (chat: Chat, preview: DropPreview)?
    func drop(atGlobal point: CGPoint) -> (drop: BoardDrop, zone: CGRect)? {
        frames?().drop(at: CGPoint(x: point.x - origin.x, y: point.y - origin.y), moving: nil).map { (drop: $0.0, zone: $0.1) }
    }
    func hover(_ chat: Chat?, atGlobal point: CGPoint) {
        guard let chat, let (drop, zone) = drop(atGlobal: point) else {
            if incoming != nil { incoming = nil }
            return
        }
        if let incoming, incoming.chat === chat, incoming.preview.drop == drop { return }
        incoming = (chat, board.preview(drop, zone: zone, moving: nil, isSlot: isSlot, in: size))
    }

    package var renaming: UUID?
    @ObservationIgnored var onChange: (() -> Void)?

    package var board: Board { history.board }
    package var name: String { board.name }

    init(_ history: BoardHistory, chats: [UUID: Chat] = [:]) {
        self.history = history
        self.chats = chats
    }

    package convenience init() {
        var board = Board()
        board.root = .leaf(BoardSection(name: "Section 1"))
        self.init(BoardHistory(board))
        renaming = board.sections.first?.id
    }

    @discardableResult
    package func edit(_ change: (inout Board) -> Void) -> [Chat] {
        let changed = history.apply(change)
        guard changed else { return [] }
        return settle()
    }

    package func undo() -> [Chat] {
        history.undo()
        return settle()
    }

    package func redo() -> [Chat] {
        history.redo()
        return settle()
    }

    private func settle() -> [Chat] {
        let ids = Set(board.tiles.map(\.id))
        let gone = chats.filter { !ids.contains($0.key) }
        for id in gone.keys { chats[id] = nil }
        if let focused, !ids.contains(focused) { self.focused = nil }
        if let zoomed, !ids.contains(zoomed) { self.zoomed = nil }
        onChange?()
        return Array(gone.values)
    }

    func close() {
        chats.removeAll()
        onChange = nil
    }

    func place(_ chat: Chat, in tile: UUID) {
        chats[tile] = chat
        onChange?()
    }

    package func isSlot(_ tile: UUID) -> Bool { chats[tile] == nil && board.section(of: tile) != nil }

    package func move(_ tile: UUID, to drop: BoardDrop) {
        if case .swap(let other) = drop, isSlot(other) {
            edit { $0.fill(other, with: tile) }
            focus(tile)
            return
        }
        let size = size
        edit { $0.move(tile, to: drop, in: size) }
    }

    package func tile(of chat: Chat) -> UUID? { chats.first { $0.value === chat }?.key }

    package var orderedChats: [Chat] { board.tiles.compactMap { chats[$0.id] } }

    func turnEnded(_ chat: Chat) {
        guard let tile = tile(of: chat), tile != focused else { return }
        unseen.insert(chat.id)
    }

    func seen(_ chat: Chat) {
        if unseen.contains(chat.id) { unseen.remove(chat.id) }
    }

    func isUnseen(_ chat: Chat) -> Bool { unseen.contains(chat.id) }

    package func focus(_ tile: UUID?) {
        focused = tile
        if let tile, let chat = chats[tile] { seen(chat) }
    }

    func live(_ full: [UUID], hovered: UUID?) -> Set<UUID> {
        var order = full
        for first in [hovered, focused].compactMap({ $0 }) where order.contains(first) {
            order.removeAll { $0 == first }
            order.insert(first, at: 0)
        }
        return Set(order.prefix(Size.Board.liveFull))
    }

    var urgent: BoardTileState {
        orderedChats.map { BoardTileState.of($0, unseen: isUnseen($0)) }.min() ?? .idle
    }

    func saved(_ tab: (Chat) -> Workspace.Saved.Tab) -> SavedBoard {
        SavedBoard(history: history, chats: Dictionary(uniqueKeysWithValues: chats.map { ($0.key.uuidString, tab($0.value)) }))
    }
}

enum BoardTileState: Int, Comparable {
    case waiting, failed, stuck, working, unseen, idle

    static func < (a: Self, b: Self) -> Bool { a.rawValue < b.rawValue }

    @MainActor static func of(_ chat: Chat, unseen: Bool) -> BoardTileState {
        if !chat.approvals.pending.isEmpty { return .waiting }
        let running = TabWork.running(chat)
        if running, chat.isBusy || chat.isWaitingForNetwork, chat.connection.stuck { return .stuck }
        if running { return .working }
        if chat.transcript.lastTurnFailed != nil { return .failed }
        return unseen ? .unseen : .idle
    }

    var word: String {
        switch self {
        case .waiting: "waiting for approval"
        case .failed: "failed"
        case .stuck: "stuck"
        case .working: "working"
        case .unseen: "done"
        case .idle: "idle"
        }
    }
}
