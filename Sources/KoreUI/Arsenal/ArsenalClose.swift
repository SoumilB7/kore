import Foundation
import KoreCore
import src

extension Workspace {
    package func arsenalClose(_ chat: Chat, closesWindow: Bool = false) -> Result<String, ArsenalRefusal> {
        var hold = chat.arsenalCloseHold
        if let box { hold.boxAway = !box.connection.isOnline }
        let boardTab = tabs.first { $0.board?.tile(of: chat) != nil }
        let own = tab(of: chat)
        guard own != nil || boardTab != nil else { return .failure(.init("That chat has no tab in its window.")) }
        let last = own.map(isLast) ?? false
        hold.lastTab = last && !closesWindow
        if let refusal = hold.refusal { return .failure(.init(refusal)) }
        let title = chat.title
        let session = chat.listedId
        let again = session.map { "kore open \(shortID($0)) brings it back." } ?? "It had no conversation, so History doesn't keep it."
        if last {
            switch arsenalCloseWindow() {
            case .failure(let refusal): return .failure(refusal)
            case .success(let said): return .success("Closed “\(title)”, its window's last tab: \(said) \(again)")
            }
        }
        if let boardTab, let tile = boardTab.board?.tile(of: chat) { detach(tile, from: boardTab, select: false) }
        guard let tab = tab(of: chat) else { return .failure(.init("Kore couldn't close it.")) }
        close(tab)
        return .success("Closed “\(title)”. " + again)
    }
}
