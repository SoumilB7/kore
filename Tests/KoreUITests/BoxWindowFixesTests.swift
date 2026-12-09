import Foundation
import HostClient
import KoreCore
import KoreModel
import LinkProtocol
import Testing

@testable import KoreUI
@testable import src

/// A box window's own fixes (replica-eval SYNTHESIS §2): no boards there yet (T15), and its
/// chats' openers kept newest last, the oldest let go (T16).
@MainActor
@Suite("box window fixes", .serialized)
struct BoxWindowFixesTests {
    /// T15: a box window's board would be gone after a relaunch, so it makes none (the + menu's
    /// item greyed with why, the command off); a Mac window does.
    @Test func aBoxWindowMakesNoBoardAndAMacWindowDoes() {
        let binding = BoxBinding(alias: "kbw-\(UUID().uuidString.prefix(6))", folder: "/home/me/app")
        let box = Workspace(folder: binding.folderURL, restore: false, box: binding)
        box.newBoard()
        box.perform(.newBoard)
        #expect(!box.tabs.contains { $0.board != nil })
        #expect(!box.can(.newBoard))
        #expect(!box.newBoardItem.enabled && box.newBoardItem.key == "Mac windows only")
        let mac = Workspace(folder: URL(fileURLWithPath: "/tmp/kbw-mac-\(UUID().uuidString.prefix(6))"), restore: false)
        #expect(mac.can(.newBoard) && mac.newBoardItem.enabled)
        mac.newBoard()
        #expect(mac.tabs.contains { $0.board != nil })
    }

    /// T16: past the most kept, the oldest opener goes; one kept again is newest; let go, gone.
    /// An older Kore's list (by id) reads in.
    @Test func aBoxsOpenersLetTheOldestGo() throws {
        let suite = "kore-openers-\(UUID().uuidString.prefix(6))"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let most = KeptOpeners.most
        KeptOpeners.most = 3
        defer { KeptOpeners.most = most }
        func keep(_ id: String, _ opener: ArsenalOpener? = ArsenalOpener(by: "lead", turn: "t")) {
            KeptOpeners.keep(opener, id: id, alias: "box", defaults: defaults)
        }
        func kept() -> [String] { KeptOpeners.all("box", defaults: defaults).map(\.id) }
        for id in ["a", "b", "c", "d"] { keep(id) }
        #expect(kept() == ["b", "c", "d"])
        keep("b")
        keep("e")
        #expect(kept() == ["d", "b", "e"])
        keep("d", nil)
        #expect(kept() == ["b", "e"])
        let opener = ArsenalOpener(by: "old", turn: nil)
        defaults.set(try JSONEncoder().encode(["z": opener, "y": opener]), forKey: "boxOpeners.older")
        #expect(KeptOpeners.all("older", defaults: defaults).map(\.id) == ["y", "z"])
    }

    /// FC2-3: past the most, an open chat's opener is never let go (its helper keeps its file
    /// guard): the oldest of the closed ones goes; all open, all stay.
    @Test func anOpenChatsOpenerStaysPastTheMost() throws {
        let suite = "kore-openers-\(UUID().uuidString.prefix(6))"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let most = KeptOpeners.most
        KeptOpeners.most = 3
        defer { KeptOpeners.most = most }
        func keep(_ id: String, open: Set<String>) {
            KeptOpeners.keep(ArsenalOpener(by: "lead", turn: "t"), id: id, alias: "box", open: { open.contains($0) }, defaults: defaults)
        }
        func kept() -> [String] { KeptOpeners.all("box", defaults: defaults).map(\.id) }
        for id in ["p", "q", "r"] { keep(id, open: []) }
        keep("s", open: ["p", "q"])
        #expect(kept() == ["p", "q", "s"])
        keep("t", open: ["p", "q", "s"])
        #expect(kept() == ["p", "q", "s", "t"])
        keep("u", open: ["p"])
        #expect(kept() == ["p", "t", "u"])
    }
}
