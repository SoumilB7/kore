import Foundation
import KoreCore
import Testing

@testable import KoreHost
@testable import LinkProtocol
@testable import src

@Suite("a box board section edited from the phone", .serialized, .ownClock, .timeLimit(.minutes(1)))
@MainActor
struct BoxSectionEditTests {
    func rig() throws -> (HostRig, StreamStandIn) {
        let rig = try HostRig()
        try rig.host.start()
        let backend = StreamStandIn()
        rig.host.services.backend = { _, _ in backend }
        return (rig, backend)
    }

    func apply(_ rig: HostRig, _ kind: ControlKind, _ args: ControlArgs) -> LinkMessage.Result {
        rig.host.apply(.control(kind, args), id: kind.rawValue, control: .full) { _ in } ?? .init(id: "", ok: false)
    }

    func win(_ rig: HostRig) -> LinkWindow? { rig.host.windows.first { $0.path.hasSuffix("work") } }

    @Test func aSectionTakesAColourAndMergesIntoAnother() throws {
        let (rig, _) = try rig()
        defer { rig.finish() }
        let a = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        let b = try #require(rig.host.newChat(folder: rig.folder.path, provider: "codex", modelId: nil))
        #expect(rig.host.layoutImport(LayoutExport(export: "e", dryRun: false, windows: [LayoutWindow(folder: rig.folder.path, chatIds: [a.id, b.id], editedAt: 1)]), id: "1").ok)
        let windowId = try #require(win(rig)?.id)
        let board = try #require(apply(rig, .boardNew, ControlArgs(windowId: windowId)).tabId)
        #expect(apply(rig, .boardAttach, ControlArgs(chatId: a.id, boardTabId: board)).ok)
        #expect(apply(rig, .boardAttach, ControlArgs(chatId: b.id, boardTabId: board, sectionId: "new")).ok)
        func sections() -> [LinkTab.Section] { win(rig)?.tabs.first { $0.id == board }?.board?.sections ?? [] }
        let (first, second) = (sections()[0].id, sections()[1].id)
        #expect(apply(rig, .boardSection, ControlArgs(boardTabId: board, sectionId: second, swatch: "b200")).ok)
        #expect(sections().map(\.swatch) == [nil, "b200"])
        #expect(apply(rig, .boardSection, ControlArgs(boardTabId: board, sectionId: second, swatch: "plaid")).code == .invalid)
        #expect(apply(rig, .boardSection, ControlArgs(name: "x", boardTabId: board, sectionId: second, swatch: "b300")).code == .invalid)
        #expect(apply(rig, .boardSection, ControlArgs(boardTabId: board, sectionId: second, mergeInto: second)).code == .invalid)
        #expect(apply(rig, .boardSection, ControlArgs(boardTabId: board, sectionId: second, mergeInto: "s_gone")).ok == false)
        #expect(apply(rig, .boardSection, ControlArgs(boardTabId: board, sectionId: second)).ok && sections().map(\.swatch) == [nil, nil])
        #expect(apply(rig, .boardSection, ControlArgs(boardTabId: board, sectionId: second, mergeInto: first)).ok)
        #expect(sections().map(\.id) == [first] && sections()[0].chatIds == [a.id, b.id])
        let wire = try JSONDecoder().decode(LinkTab.Section.self, from: JSONEncoder().encode(LinkTab.Section(id: "s", name: "", chatIds: [], swatch: "b400")))
        #expect(wire.swatch == "b400")
    }
}
