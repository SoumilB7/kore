import AppKit
import HostClient
import KoreCore
import Testing

@testable import KoreUI

/// A drag over an explorer's tree: the folder each place points at, what a drop does there
/// (and the badge saying so), and collapsed folders springing open under a held drag.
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
        // Same device from a Kore tree: moves, ⌥ copies.
        #expect(DropRules.act(kore, into: src, flags: []) == .move)
        #expect(DropRules.act(kore, into: src, flags: .option) == .copy)
        // Finder's files: copy, ⌘ moves.
        #expect(DropRules.act(finder, into: src, flags: []) == .copy)
        #expect(DropRules.act(finder, into: src, flags: .command) == .move)
        // Across devices: copy, ⌘ moves.
        #expect(DropRules.act(kore, into: box, flags: []) == .copy)
        #expect(DropRules.act(kore, into: box, flags: .command) == .move)
        #expect(DropRules.act(boxRows, into: src, flags: []) == .copy)
        #expect(DropRules.act(boxRows, into: box.child("deep"), flags: []) == .move)
        // A folder into itself or below it, a move into its own folder, an offline box, a place
        // that can't be written: nothing.
        let folder = DragSources(places: [src], fromKore: true)
        #expect(DropRules.act(folder, into: src, flags: []) == .refused)
        #expect(DropRules.act(folder, into: src.child("deep"), flags: .option) == .refused)
        #expect(DropRules.act(kore, into: .mac("/r"), flags: []) == .refused)
        #expect(DropRules.act(kore, into: .mac("/r"), flags: .option) == .copy)
        #expect(DropRules.act(kore, into: box, flags: [], reachable: false) == .refused)
        #expect(DropRules.act(finder, into: src, flags: [], writable: false) == .refused)
        // The badge.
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
        /// Busy test runs run the main actor late: wait for it, up to a few seconds.
        func until(_ check: () -> Bool) async throws {
            for _ in 0..<300 where !check() { try await Task.sleep(for: .milliseconds(10)) }
        }
        // Over one, then on to another before it opens: only the second opens, after the delay.
        over("/r/src")
        #expect(dropping.target == "/r/src" && dropping.badge?.text == "Copy to x/" && open.isEmpty)
        let held = Date()
        over("/r/docs")
        try await until { open.contains("/r/docs") }
        #expect(open == ["/r/docs"] && dropping.sprung == ["/r/docs"])
        #expect(opened.first.map { $0.1.timeIntervalSince(held) >= 0.19 } == true)
        // Deeper, then dropped there: the folders above stay open.
        over("/r/docs/deep")
        try await until { open.contains("/r/docs/deep") }
        dropping.ended(droppedInto: "/r/docs/deep")
        #expect(open == ["/r/docs", "/r/docs/deep"] && dropping.target == nil && dropping.badge == nil)

        // Another drag springs one open and leaves without dropping: it closes.
        over("/r/src")
        try await until { open.contains("/r/src") }
        dropping.out(row: "/r/src")
        try await until { !open.contains("/r/src") }
        #expect(!open.contains("/r/src") && dropping.badge == nil)

        // Refused (a folder into itself): no target, nothing opens, the badge says so.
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

    /// The owner (0.3.14): a folder dragged under another did nothing. AppKit is told a copy for
    /// a move (SwiftUI's own drags offer it nothing else, so a move was turned away and the drop
    /// never came); the drop still moves, as the badge says.
    @Test func aMoveIsProposedToAppKitAsACopyAndStillMoves() {
        #expect(DropRules.proposal(.move) == .copy && DropRules.proposal(.copy) == .copy && DropRules.proposal(.refused) == .forbidden)
        let rows = DragSources(places: [.mac("/r/Z-docs/agent-v1")], fromKore: true)
        #expect(DropRules.act(rows, into: .mac("/r/Agents"), flags: []) == .move)
        let boxRows = DragSources(places: [.box(alias: "mybox", path: "/home/me/Onfinance/Z-docs/agent-v1")], fromKore: true)
        let into = FilePlace.box(alias: "mybox", path: "/home/me/Onfinance/Agents")
        #expect(DropRules.act(boxRows, into: into, flags: []) == .move)
        #expect(DropRules.badge(.move, sources: boxRows, into: into, shown: "Agents") == "Move to Agents/")
    }

    /// A folder opened through a link: its rows are named by the link, the drag's files by where
    /// it leads. They're still the tree's own rows, so a drop moves them (it copied).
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
        let sources = DragSources.mac([onBoard], tree: [row].map(realPath))
        #expect(sources.fromKore && sources.places == [.mac(onBoard)])
        #expect(DropRules.act(sources, into: .mac(realPath(link.appendingPathComponent("Agents").path)), flags: []) == .move)
        // The tree's names as they were: Finder's files, a copy.
        #expect(!DragSources.mac([onBoard], tree: [row]).fromKore)
    }
}
