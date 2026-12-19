import Foundation
import KoreModel
@testable import src
import Testing

@testable import KoreUI

@MainActor
@Suite("a board section edited from the link", .serialized)
struct BoardSectionEditTests {
    @Test func aSectionTakesAColourAndMergesIntoAnother() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("board-section-\(UUID().uuidString.prefix(6))")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let workspace = Workspace(folder: folder, restore: false)
        defer { workspace.closeAll() }
        workspace.newBoard()
        let tab = try #require(workspace.boardTabs.first)
        let model = try #require(tab.board)
        model.edit { $0.addSection(at: .right, BoardSection(name: "Later")) }
        let (first, second) = (model.board.sections[0].id, model.board.sections[1].id)
        #expect(workspace.linkEditSection(second, on: tab, swatch: .some(.b200)))
        #expect(model.board.section(second)?.swatch == .b200)
        #expect(workspace.linkEditSection(second, on: tab, swatch: .some(nil)) && model.board.section(second)?.swatch == nil)
        #expect(workspace.linkEditSection(second, on: tab, name: "Soon") && model.board.section(second)?.name == "Soon")
        #expect(!workspace.linkEditSection(second, on: tab, into: second))
        #expect(!workspace.linkEditSection(second, on: tab, into: UUID()))
        #expect(workspace.linkEditSection(second, on: tab, into: first))
        #expect(model.board.sections.map(\.id) == [first])
    }
}
