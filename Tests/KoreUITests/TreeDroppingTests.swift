import AppKit
import HostClient
import KoreCore
import Testing

@testable import KoreUI

@MainActor
struct TreeDroppingTests {
    @Test func aFolderRowItsFileRowsAndTheEmptySpaceEachTargetTheirFolder() {
        #expect(DropRules.target(row: "/r/src", isFolder: true, root: "/r") == "/r/src")
        #expect(DropRules.target(row: "/r/src/a.swift", isFolder: false, root: "/r") == "/r/src")
        #expect(DropRules.target(row: "/r/README.md", isFolder: false, root: "/r") == "/r")
        #expect(DropRules.target(row: nil, isFolder: false, root: "/r") == "/r")
    }

    @Test func eachDragDoesWhatFinderWouldAndSaysSo() {
        let src = FilePlace.mac("/r/src"), box = FilePlace.box(alias: "mybox", path: "/srv/w")
        let kore = DragSources(places: [.mac("/r/a.txt")], fromKore: true)
        let finder = DragSources(places: [.mac("/Users/me/Downloads/a.txt")], fromKore: false)
        let boxRows = DragSources(places: [.box(alias: "mybox", path: "/srv/w/a.txt")], fromKore: true)
        #expect(DropRules.act(kore, into: src, flags: []) == .move)
        #expect(DropRules.act(kore, into: src, flags: .option) == .copy)
        #expect(DropRules.act(finder, into: src, flags: []) == .copy)
        #expect(DropRules.act(finder, into: src, flags: .command) == .move)
        #expect(DropRules.act(kore, into: box, flags: []) == .copy)
        #expect(DropRules.act(kore, into: box, flags: .command) == .move)
        #expect(DropRules.act(boxRows, into: src, flags: []) == .copy)
        #expect(DropRules.act(boxRows, into: box.child("deep"), flags: []) == .move)
        let folder = DragSources(places: [src], fromKore: true)
        #expect(DropRules.act(folder, into: src, flags: []) == .refused)
        #expect(DropRules.act(folder, into: src.child("deep"), flags: .option) == .refused)
        #expect(DropRules.act(kore, into: .mac("/r"), flags: []) == .refused)
        #expect(DropRules.act(kore, into: .mac("/r"), flags: .option) == .copy)
        #expect(DropRules.act(kore, into: box, flags: [], reachable: false) == .refused)
        #expect(DropRules.act(finder, into: src, flags: [], writable: false) == .refused)
        #expect(DropRules.badge(.copy, sources: finder, into: src, shown: "src") == "Copy to src/")
        #expect(DropRules.badge(.move, sources: kore, into: box, shown: "w") == "Move to mybox: w/")
        #expect(DropRules.badge(.refused, sources: folder, into: src, shown: "src") == "Can't drop here")
    }

    @Test func aHeldCollapsedFolderSpringsOpenAndClosesWhenTheDragLeaves() async throws {
        let dropping = TreeDropping()
        dropping.springDelay = .milliseconds(200)
        dropping.leaveDelay = .milliseconds(50)
        var open: Set<String> = []
        var opened: [(String, Date)] = []
        dropping.isOpen = { open.contains($0) }
        dropping.expand = {
            open.insert($0)
            opened.append(($0, Date()))
        }
        dropping.collapse = { open.remove($0) }
        func over(_ folder: String, act: DropAct = .copy) {
            dropping.over(row: folder, isFolder: true, folder: folder, point: .zero, act: act, text: "Copy to x/")
        }
        func until(_ check: () -> Bool) async throws {
            for _ in 0..<300 where !check() { try await Task.sleep(for: .milliseconds(10)) }
        }
        over("/r/src")
        #expect(dropping.target == "/r/src" && dropping.badge?.text == "Copy to x/" && open.isEmpty)
        let held = Date()
        over("/r/docs")
        try await until { open.contains("/r/docs") }
        #expect(open == ["/r/docs"] && dropping.sprung == ["/r/docs"])
        #expect(opened.first.map { $0.1.timeIntervalSince(held) >= 0.19 } == true)
        over("/r/docs/deep")
        try await until { open.contains("/r/docs/deep") }
        dropping.ended(droppedInto: "/r/docs/deep")
        #expect(open == ["/r/docs", "/r/docs/deep"] && dropping.target == nil && dropping.badge == nil)

        over("/r/src")
        try await until { open.contains("/r/src") }
        dropping.out(row: "/r/src")
        try await until { !open.contains("/r/src") }
        #expect(!open.contains("/r/src") && dropping.badge == nil)

        over("/r/lib", act: .refused)
        #expect(dropping.target == nil && dropping.badge?.refused == true)
        try await Task.sleep(for: .milliseconds(400))
        #expect(!open.contains("/r/lib"))
        #expect(TreeDropping.toClose(["/a", "/a/b", "/c"], droppedInto: "/a/b/x") == ["/c"])
    }

    @Test func aCarrysHiddenCopiesNeverShow() {
        #expect(FileCarry.isStaging(".proj.kore-1a2b3c4d"))
        #expect(FileCarry.isStaging(".kore-copy-1a2b3c4d"))
        #expect(!FileCarry.isStaging(".env") && !FileCarry.isStaging("notes.kore-1a2b3c4d") && !FileCarry.isStaging(".a.kore-zzzzzzzz"))
    }

    // SwiftUI drags offer only copy; propose copy to AppKit for a move or the drop never arrives.
    @Test func aMoveIsProposedToAppKitAsACopyAndStillMoves() {
        #expect(DropRules.proposal(.move) == .copy && DropRules.proposal(.copy) == .copy && DropRules.proposal(.refused) == .forbidden)
        let rows = DragSources(places: [.mac("/r/Z-docs/agent-v1")], fromKore: true)
        #expect(DropRules.act(rows, into: .mac("/r/Agents"), flags: []) == .move)
        let boxRows = DragSources(places: [.box(alias: "mybox", path: "/home/me/Onfinance/Z-docs/agent-v1")], fromKore: true)
        let into = FilePlace.box(alias: "mybox", path: "/home/me/Onfinance/Agents")
        #expect(DropRules.act(boxRows, into: into, flags: []) == .move)
        #expect(DropRules.badge(.move, sources: boxRows, into: into, shown: "Agents") == "Move to Agents/")
    }

    @Test func aTreeOpenedThroughALinkStillMovesItsRows() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("tree-link-\(UUID().uuidString.prefix(6))")
        defer { try? FileManager.default.removeItem(at: root) }
        let real = root.appendingPathComponent("real")
        try FileManager.default.createDirectory(at: real.appendingPathComponent("Z-docs/agent-v1"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: real.appendingPathComponent("Agents"), withIntermediateDirectories: true)
        let link = root.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: real)
        let row = link.appendingPathComponent("Z-docs/agent-v1").path
        let onBoard = realPath(row)
        #expect(onBoard != row)
        let sources = DragSources.mac([onBoard], tree: [row])
        #expect(sources.fromKore && sources.places == [.mac(onBoard)])
        #expect(DropRules.act(sources, into: .mac(realPath(link.appendingPathComponent("Agents").path)), flags: []) == .move)
    }
}
