import LinkProtocol
import Testing

@testable import KoreUI

@MainActor
@Suite("a switched pair keeps its mirror synced")
struct SideKeepsSyncTests {
    @Test func eitherSideOfASwitchedWindowKeepsTheMirror() {
        #expect(!MacSides.keepsSynced(nil))
        #expect(MacSides.keepsSynced(WindowSide(host: "MacBook")), "this Mac is active")
        #expect(!MacSides.keepsSynced(WindowSide()), "never switched, the box runs it: the owner's background setting decides")
        #expect(MacSides.keepsSynced(WindowSide(gen: 2)), "back on the box after a switch: the Mac's mirror keeps up")
        #expect(MacSides.keepsSynced(WindowSide(pending: .init(op: "op-1", to: "mac", at: 1))))
    }
}
