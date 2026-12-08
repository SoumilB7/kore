import AppKit
import Foundation
import LinkProtocol
import Testing

@testable import KoreLink
@testable import KoreUI

/// The windows a phone is sent (`LinkSnapshot.workspaces`): each open window once, in the order
/// they opened. The owner's 0.3.11 phone showed two "OnFinance · ~/Code" pills for one window: a
/// closed window's workspace (its NSWindow kept, as SwiftUI keeps it) listed beside the folder's
/// window opened again, under the same id.
@MainActor
@Suite("the windows a phone is sent", .serialized)
struct LinkWindowListTests {
    /// Folders of this test's own: other suites' windows may be open in this process too.
    @MainActor final class Folders {
        /// Its own token in every folder's path (a path may come back resolved: /private/var).
        let token = "kwl-\(UUID().uuidString.prefix(8))"
        var root: URL { FileManager.default.temporaryDirectory.appendingPathComponent(token) }
        func mine(_ workspace: Workspace) -> Bool { workspace.folder.path.contains(token) }
        var windows: [NSWindow] = []
        var workspaces: [Workspace] = []

        func folder(_ name: String) -> URL {
            let url = root.appendingPathComponent(name)
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }

        /// The folder's window as Kore opens one: its workspace, then the NSWindow it's shown in.
        func open(_ name: String, restore: Bool = false) -> Workspace {
            let workspace = Workspace.forWindow(folder(name), restore: restore)
            show(workspace)
            return workspace
        }

        func show(_ workspace: Workspace) {
            let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled, .closable], backing: .buffered, defer: true)
            // As SwiftUI keeps a closed window's NSWindow (and its workspace with it).
            window.isReleasedWhenClosed = false
            workspace.window = window
            windows.append(window)
            workspaces.append(workspace)
        }

        /// Its window closed as its close button closes it: the workspace hears it on the main queue.
        func close(_ workspace: Workspace) async {
            workspace.window?.close()
            for _ in 0..<100 where !workspace.isClosed { await drainMain() }
        }

        /// What a phone is sent of these folders' windows: names in order, with their ids.
        func sent() -> [String] {
            LinkSnapshot.workspaces().filter(mine).map { LinkSnapshot.window($0).name }
        }

        func sentIDs() -> [String] {
            LinkSnapshot.workspaces().filter(mine).map { LinkSnapshot.window($0).id }
        }

        func finish() async {
            for workspace in workspaces where !workspace.isClosed { await close(workspace) }
            try? FileManager.default.removeItem(at: root)
        }
    }

    /// A device's page on the phone lists that device's own windows and chats (owner,
    /// 2026-12-06): mybox's ~/Onfinance, open here as a box window, showed under the Mac beside
    /// the Mac's own OnFinance, its chats in the Mac's "All". It's listed under mybox, from the
    /// box's own link; the Mac sends neither the window nor its chats.
    @Test func aBoxWindowHereIsNeverSentAsTheMacs() async throws {
        let folders = Folders()
        let mac = folders.open("OnFinance")
        let binding = BoxBinding(alias: "lwl-box", folder: "~/\(folders.token)/Onfinance")
        let box = Workspace(folder: binding.folderURL, restore: false, box: binding)
        let tab = ChatTab()
        tab.chat = binding.newChat(.claude)
        box.tabs = [tab]
        folders.show(box)
        #expect(box.boxFolder != nil && !box.isClosed)
        // Both are open here; only the Mac's own goes to a phone.
        #expect(LinkSnapshot.workspaces().filter(folders.mine).count == 2)
        let source = LinkSnapshotSource()
        let sent = source.windows(view: .full).filter { $0.path.contains(folders.token) }
        #expect(sent.map(\.name) == ["OnFinance"] && sent.map(\.id) == [LinkSnapshot.windowID(mac)])
        #expect(LinkWindowStory.shown.contains(LinkSnapshot.windowID(mac)) && !LinkWindowStory.shown.contains(LinkSnapshot.windowID(box)))
        // Nor its chats: "All" counts the Mac's own only.
        let chats = source.chats()
        #expect(!LinkSnapshot.chats(box).isEmpty)
        #expect(LinkSnapshot.chats(box).allSatisfy { chats[$0.id.uuidString] == nil })
        #expect(LinkSnapshot.chats(mac).allSatisfy { chats[$0.id.uuidString] != nil })
        for chat in LinkSnapshot.chats(box) { chat.close() }
        await folders.finish()
    }

    @Test func aFolderOpenedAgainIsOneWindow() async throws {
        let folders = Folders()
        let first = folders.open("OnFinance")
        _ = folders.open("kore")
        await folders.close(first)
        #expect(first.isClosed && first.window != nil)
        #expect(folders.sent() == ["kore"])
        let again = folders.open("OnFinance")
        #expect(again !== first)
        #expect(folders.sent() == ["kore", "OnFinance"])
        #expect(Set(folders.sentIDs()).count == folders.sentIDs().count)
        await folders.finish()
    }

    /// Kore restarted: its windows come back restored, each once.
    @Test func restoredWindowsAreOnceEach() async throws {
        let folders = Folders()
        let a = folders.open("app")
        let b = folders.open("site")
        await folders.close(a)
        await folders.close(b)
        _ = folders.open("app", restore: true)
        _ = folders.open("site", restore: true)
        #expect(folders.sent() == ["app", "site"])
        await folders.finish()
    }

    /// Two live workspaces of one folder (its window id is the folder's): one goes, the newest.
    @Test func oneFoldersTwoWorkspacesAreOneWindow() async throws {
        let folders = Folders()
        let older = Workspace(folder: folders.folder("OnFinance"), restore: false)
        folders.show(older)
        let newer = Workspace(folder: folders.folder("OnFinance"), restore: false)
        folders.show(newer)
        #expect(folders.sent() == ["OnFinance"])
        #expect(LinkSnapshot.workspaces().filter(folders.mine).first === newer)
        await folders.finish()
    }

    /// The order they opened in, every time it's asked (not the hash order of `Workspace.all`).
    @Test func windowsGoInTheOrderTheyOpened() async throws {
        let folders = Folders()
        let names = (1...12).map { "w\($0)" }
        for name in names { _ = folders.open(name) }
        #expect(folders.sent() == names)
        await folders.close(folders.workspaces[3])
        #expect(folders.sent() == names.filter { $0 != "w4" })
        _ = folders.open("w4")
        #expect(folders.sent() == names.filter { $0 != "w4" } + ["w4"])
        await folders.finish()
    }
}
