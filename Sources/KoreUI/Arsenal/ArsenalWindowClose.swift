import AppKit
import Foundation
import KoreCore
import src

/// An agent closing a whole window (the owner via Kore-main, for 0.3.12): `window.close`, and a
/// close or archive of a window's last tab. Who may is the agent channel's
/// (`AgentChannel.windowRefusal`): Act limited and unlimited a window all of whose tabs the caller
/// opened, Act device any. Here: whether nothing in it would be lost, and the close itself, as the
/// phone's close does it (`linkCloseWindow`) but never forced. Never the caller's own window or the
/// last one.
extension Workspace {
    /// Every tab is a chat `opener` opened and nobody took over: no file, board or sub-agent's tab,
    /// none of the user's chats. A window with no tabs is nobody's.
    package func arsenalOpenedAll(by opener: String) -> Bool {
        tabs.allSatisfy { tab in
            guard tab.board == nil, tab.file == nil, tab.agent == nil, let chat = tab.chat else { return tab.isEmpty }
            return chat.isHelper(of: opener)
        }
    }

    /// The chats in it: its tabs' and its boards' tiles', once each.
    var arsenalChats: [Chat] {
        var seen = Set<ObjectIdentifier>()
        return tabs.flatMap { [$0.chat].compactMap { $0 } + ($0.board?.orderedChats ?? []) }.filter { seen.insert(ObjectIdentifier($0)).inserted }
    }

    /// Why closing the window now would lose something, first one first; nil when nothing would.
    /// A chat's own holds (it works, a card waits, text or files unsent, sub-agents or commands
    /// running, its box away), then a busy terminal, then a file's unsaved edits.
    package func arsenalWindowHold() -> String? {
        for chat in arsenalChats {
            var hold = chat.arsenalCloseHold
            if let box { hold.boxAway = !box.connection.isOnline }
            if let refusal = hold.refusal { return "“\(chat.title)” in it: " + refusal }
        }
        if terminals.workingCount > 0 { return "A terminal in it is busy." }
        flushAutoSaves()
        if !unsavedFiles.isEmpty { return "A file in it has unsaved edits: save or discard them first." }
        return nil
    }

    /// The window closed as its close button closes it, once nothing in it would be lost; its
    /// chats go to History as a closed window's do (⇧⌘N's Reopen brings the window back).
    package func arsenalCloseWindow() -> Result<String, ArsenalRefusal> {
        guard window != nil, !isClosed else { return .failure(.init("That window isn't open in Kore any more.")) }
        if let why = arsenalWindowHold() { return .failure(.init(why)) }
        let name = windowName
        switch linkCloseWindow(force: false) {
        case .closed: return .success("Closed the \(name) window.")
        case .asks: return .failure(.init(ArsenalCloseHold.turnLine))
        case .unsaved: return .failure(.init("A file in it has unsaved edits: save or discard them first."))
        case .gone: return .failure(.init("That window isn't open in Kore any more."))
        case .refused: return .failure(.init("The window didn't close."))
        }
    }

    /// Why an agent's close may not take this window, whoever may: the caller's own, or the only
    /// window open.
    package func arsenalWindowKept(caller: Chat?) -> String? {
        if let caller, arsenalChats.contains(where: { $0 === caller }) { return "That's this chat's own window." }
        if Self.arsenalOpenWindows().filter({ $0 !== self }).isEmpty { return "It's Kore's last window: only you close it." }
        return nil
    }

    /// The windows open now, as `openWindows` has them (tests: a world of their own).
    package static var arsenalOpenWindows: @MainActor () -> [Workspace] = { openWindows() }
}
