import Foundation
import KoreCore
import src

extension Workspace {
    /// A chat closed as its tab's close closes it (`close`): it goes to History, ⇧⌘T and
    /// `chat.open` bring it back, and a box's chat closes on the box. On a board, its tile goes as
    /// Remove from the board takes it, then its tab closes. Answers with what the caller needs to
    /// open it again. Its window's last tab: the window closes with it, as ⌘W there closes it, when
    /// the caller may close the window (`closesWindow`); else it's the user's to close.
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
        let again = session.map { "kore open \($0.prefix(8).lowercased()) brings it back." } ?? "It had no conversation, so History doesn't keep it."
        if last {
            // The window goes, as its last tab's ⌘W takes it.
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
