import Foundation
import LinkProtocol
import src

@MainActor
final class HostAttention {
    private(set) var ledger = AttentionLedger()
    private var url: URL?

    func load(state: URL, at now: Int64) {
        let url = state.appendingPathComponent("attention.json")
        self.url = url
        switch HostLayoutStore.read(url, as: AttentionLedger.Kept.self) {
        case .missing: break
        case .bad: HostJournal.note("state rebuilt", ["files": HostLayoutStore.setAside(url, at: now)])
        case .read(let kept, _): ledger = AttentionLedger(kept)
        }
    }

    private func save() {
        guard let url else { return }
        _ = HostLayoutStore.save(ledger.kept, extra: [:], to: url)
    }

    func seen(chat: String, upTo seen: Int) -> LinkMessage? {
        guard let event = ledger.seen(chat: chat, upTo: seen) else { return nil }
        save()
        return event
    }

    func changed(_ hc: HostChat, present: Bool) -> [LinkMessage] {
        present ? ledger.update(chat: hc.id, items: Self.items(hc)) : ledger.remove(chat: hc.id)
    }

    func turnEnded(_ hc: HostChat, turn: String?, outcome: TurnOutcome, at now: Date = Date()) -> LinkMessage? {
        let ended: AttnTurn.Outcome
        switch outcome {
        case .completed: ended = .finished
        case .interrupted: return nil
        default: ended = .failed
        }
        let message = ledger.turnEnded(
            AttnTurn(
                chatId: hc.id, provider: hc.record.provider, window: Self.window(hc), chatTitle: hc.title,
                turnId: turn ?? UUID().uuidString, outcome: ended, at: (now.timeIntervalSince1970 * 1000).rounded()))
        save()
        return message
    }

    static func items(_ hc: HostChat) -> [AttnItem] {
        guard let chat = hc.chat else { return [] }
        let window = window(hc)
        func item(_ kind: AttnItem.Kind, _ cardId: String) -> AttnItem {
            AttnItem(chatId: hc.id, provider: hc.record.provider, window: window, chatTitle: hc.title, kind: kind, cardId: cardId)
        }
        var items = chat.approvals.pending.map { item(AttnItem.kind(HostMeta.kind($0)), $0.id) }
        if chat.approvals.offerImplementPlan { items.append(item(.planReady, chat.approvals.planReadyCard)) }
        return items
    }

    static func window(_ hc: HostChat) -> String { URL(fileURLWithPath: hc.record.folder).lastPathComponent }
}
