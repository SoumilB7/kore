import AppKit
import Foundation
import LinkProtocol
import Testing

@testable import KoreLink
@testable import KoreUI

@MainActor
@Suite("the windows a phone is sent", .serialized)
struct LinkWindowListTests {
    @MainActor final class Folders {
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

        func open(_ name: String, restore: Bool = false) -> Workspace {
            let workspace = Workspace.forWindow(folder(name), restore: restore)
            show(workspace)
            return workspace
        }

        func show(_ workspace: Workspace) {
            let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled, .closable], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            workspace.window = window
            windows.append(window)
            workspaces.append(workspace)
        }

        func close(_ workspace: Workspace) async {
            workspace.window?.close()
            for _ in 0..<100 where !workspace.isClosed { await drainMain() }
        }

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
        #expect(LinkSnapshot.workspaces().filter(folders.mine).count == 2)
        let source = LinkSnapshotSource()
        let sent = source.windows(view: .full).filter { $0.path.contains(folders.token) }
        #expect(sent.map(\.name) == ["OnFinance"] && sent.map(\.id) == [LinkSnapshot.windowID(mac)])
        #expect(LinkWindowStory.shown.contains(LinkSnapshot.windowID(mac)) && !LinkWindowStory.shown.contains(LinkSnapshot.windowID(box)))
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
