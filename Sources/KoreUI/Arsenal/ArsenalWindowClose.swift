import AppKit
import Foundation
import KoreCore
import src

extension Workspace {
    package func arsenalOpenedAll(by opener: String) -> Bool {
        tabs.allSatisfy { tab in
            guard tab.board == nil, tab.file == nil, tab.agent == nil, let chat = tab.chat else { return tab.isEmpty }
            return chat.isHelper(of: opener)
        }
    }

    var arsenalChats: [Chat] {
        var seen = Set<ObjectIdentifier>()
        return tabs.flatMap { [$0.chat].compactMap { $0 } + ($0.board?.orderedChats ?? []) }.filter { seen.insert(ObjectIdentifier($0)).inserted }
    }

    func arsenalWindowHold() -> String? {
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

    package func arsenalCloseWindow() -> Result<String, ArsenalRefusal> {
        guard window != nil, !isClosed else { return .failure(.init("That window isn't open in Kore any more.")) }
        if let why = arsenalWindowHold() { return .failure(.init(why)) }
        let name = windowName
        switch linkCloseWindow(force: false) {
        case .closed: return .success("Closed the \(name) window.")
        case .asks: return .failure(.init(ArsenalCloseHold.turnLine))
        case .held(let line): return .failure(.init(line))
        case .unsaved: return .failure(.init("A file in it has unsaved edits: save or discard them first."))
        case .gone: return .failure(.init("That window isn't open in Kore any more."))
        case .refused: return .failure(.init("The window didn't close."))
        }
    }

    package func arsenalWindowKept(caller: Chat?) -> String? {
        if let caller, arsenalChats.contains(where: { $0 === caller }) { return "That's this chat's own window." }
        if Self.arsenalOpenWindows().filter({ $0 !== self }).isEmpty { return "It's Kore's last window: only you close it." }
        return nil
    }

    static var arsenalOpenWindows: @MainActor () -> [Workspace] = { openWindows() }
}
