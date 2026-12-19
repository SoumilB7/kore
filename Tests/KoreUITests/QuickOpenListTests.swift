import Foundation
import Testing

@testable import KoreUI

@MainActor
struct QuickOpenListTests {
    @Test func aRecentFileOutsideTheFolderOpensWhereItIs() {
        let workspace = Workspace(folder: URL(fileURLWithPath: "/tmp/qo-\(UUID().uuidString.prefix(6))"), restore: false)
        defer { workspace.closeAll() }
        let root = workspace.folder.path
        let list = QuickOpenList()
        list.search("", recent: ["/elsewhere/notes.md", root + "/Sources/a.swift"].map(workspace.relativePath))
        #expect(list.matches.map { QuickOpenList.full($0.path, root: root) } == ["/elsewhere/notes.md", root + "/Sources/a.swift"])
    }

    @Test func arrowKeysMoveTheSelectionWithoutRankingAgain() {
        let list = QuickOpenList()
        list.listed(["Sources/app.swift", "Sources/apple.swift", "README.md"])
        list.search("app", recent: [])
        let ranks = list.ranks
        #expect(list.matches.count == 2 && list.selected == 0)
        list.move(1)
        list.move(1)
        #expect(list.selected == 1)
        list.move(-5)
        #expect(list.selected == 0 && list.ranks == ranks)
    }

    @Test func aLateBoxReplyDoesNotReplaceTheNewerOne() {
        let list = QuickOpenList()
        list.search("ab", recent: [])
        list.search("abc", recent: [])
        list.listed(["abc.swift"], for: "abc")
        list.listed(["ab.swift", "abx.swift"], for: "ab")
        #expect(list.index == ["abc.swift"] && list.matches.map(\.path) == ["abc.swift"])
    }

    @Test func goToLineRanksNothing() {
        let list = QuickOpenList()
        list.listed(["a.swift"])
        list.search(nil, recent: ["a.swift"])
        #expect(list.matches.isEmpty)
    }
}
