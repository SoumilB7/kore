import AppKit
import Foundation
import KoreCore
@testable import KoreLink
import LinkProtocol
import Testing
import src

@testable import KoreUI

/// The Mac's folder windows in this process, opened and closed as Kore's are: a workspace, then
/// the NSWindow it shows in (kept once closed, as SwiftUI keeps it).
@MainActor
final class MacDesk {
    let root: URL
    private(set) var open: [String: Workspace] = [:]
    private var windows: [NSWindow] = []

    init(_ root: URL) { self.root = root.appendingPathComponent("desk") }

    func folder(_ name: String) -> URL {
        let url = root.appendingPathComponent(name)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @discardableResult
    func openWindow(_ name: String) -> Workspace {
        let workspace = Workspace.forWindow(folder(name), restore: false)
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 200, height: 100), styleMask: [.titled, .closable], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        workspace.window = window
        windows.append(window)
        open[name] = workspace
        return workspace
    }

    /// Closed with its close button (its workspace hears it on the main queue, which the world drains).
    func closeWindow(_ name: String) { open.removeValue(forKey: name)?.window?.close() }

    /// Its folder renamed in Finder: the window follows it.
    func rename(_ name: String, to new: String) {
        guard let workspace = open.removeValue(forKey: name) else { return }
        let moved = root.appendingPathComponent(new)
        try? FileManager.default.moveItem(at: folder(name), to: moved)
        workspace.move(to: moved)
        open[new] = workspace
    }

    func id(_ name: String) -> String? { open[name].map(LinkSnapshot.windowID) }

    func finish() {
        for name in Array(open.keys) { closeWindow(name) }
    }
}

extension KoreNetSystemTests {
    /// The owner's 0.3.11 phone bugs: two pills for one window, a close from the phone that did
    /// nothing it said, and a window list that went stale. The phone on KoreNet follows the Mac's
    /// windows as they open, close, open again, are renamed and have their tabs moved, each once
    /// and in the order they opened; its close of a window with a working chat is answered with
    /// the Mac's words and the window stays, and with force it closes; a window closed while the
    /// phone is away is gone from it once it's back.
    @Test func thePhoneFollowsTheMacsWindowsAndClosesOne() async throws {
        try await play("phone follows the Mac's windows, closes one · W1 W2 W3", windows: true) { w in
            let desk = MacDesk(w.root)
            defer { desk.finish() }
            await w.koreNetOn()
            await w.plus()
            let pixel = w.phone("Pixel 9")
            await w.joinPhone(pixel)
            @MainActor func names() -> [String] { pixel.macWindows.map(\.name) }
            @MainActor func once() -> Bool { Set(pixel.macWindows.map(\.id)).count == pixel.macWindows.count }

            // W3: live, in the order they opened.
            await w.step("OnFinance's window opens", .event("window"), until: { names() == ["OnFinance"] }) { desk.openWindow("OnFinance") }
            await w.step("kore's window opens", .event("window"), until: { names() == ["OnFinance", "kore"] }) { desk.openWindow("kore") }
            // W1: closed, then opened again: one pill, the same id.
            let id = desk.id("OnFinance")
            await w.step("OnFinance's window closes", .event("window closed"), until: { names() == ["kore"] }) { desk.closeWindow("OnFinance") }
            await w.step("OnFinance opens again", .event("window"), until: { names() == ["kore", "OnFinance"] }) { desk.openWindow("OnFinance") }
            #expect(once(), "\(pixel.macWindows)")
            #expect(desk.id("OnFinance") == id)
            await w.step("kore's folder is renamed", .event("folder renamed"), until: { names() == ["kore-app", "OnFinance"] }) { desk.rename("kore", to: "kore-app") }
            let window = try #require(desk.open["OnFinance"])
            let notes = desk.folder("OnFinance").appendingPathComponent("notes.md")
            let plan = desk.folder("OnFinance").appendingPathComponent("plan.md")
            try "n\n".write(to: notes, atomically: true, encoding: .utf8)
            try "p\n".write(to: plan, atomically: true, encoding: .utf8)
            let onFinance = try #require(desk.id("OnFinance"))
            await w.step("two files open there", .event("tabs"), until: { pixel.macTabs(onFinance).suffix(2) == ["notes.md", "plan.md"] }) {
                window.openFile(notes)
                window.openFile(plan)
            }
            await w.step("plan.md is moved first", .event("tab moved"), until: { pixel.macTabs(onFinance).first == "plan.md" }) {
                if let tab = window.tabs.first(where: { $0.file?.url.lastPathComponent == "plan.md" }) { window.moveTab(tab, to: 0) }
            }

            // W2: the phone's close. A chat working there: the Mac's words, and the window stays.
            let chat = Chat(provider: try #require(Registry.provider("claude")), folder: window.folder)
            let tab = ChatTab()
            tab.chat = chat
            window.tabs.append(tab)
            chat.status.setRunning(true)
            var asked: String?
            await w.step("the phone closes OnFinance", .event("phone close"), until: { pixel.answer(asked) != nil }) {
                asked = pixel.command(#"{"type":"window.close","windowId":"\#(onFinance)"}"#)
            }
            let refused = pixel.answer(asked)
            #expect(refused?.ok == false && refused?.code == "confirm.close", "\(String(describing: refused))")
            #expect(refused?.message == "A chat or terminal in it is working; closing stops it. Send again with force.")
            #expect(!window.isClosed && names() == ["kore-app", "OnFinance"])
            await w.step("the phone closes it anyway", .event("phone close"), until: { pixel.answer(asked)?.ok == true && names() == ["kore-app"] }) {
                asked = pixel.command(#"{"type":"window.close","windowId":"\#(onFinance)","force":true}"#)
            }
            #expect(window.isClosed)
            // Gone already: said so, not done again.
            await w.step("the phone closes it again", .event("phone close"), until: { pixel.answer(asked) != nil }) {
                asked = pixel.command(#"{"type":"window.close","windowId":"\#(onFinance)"}"#)
            }
            #expect(pixel.answer(asked)?.code == "gone.window", "\(String(describing: pixel.answer(asked)))")

            // W3: a window closed while the phone is away isn't there once it's back.
            await w.step("the phone app quits", .event("phone quit")) { pixel.quit() }
            await w.step("kore-app's window closes", .event("window closed")) { desk.closeWindow("kore-app") }
            #expect(names() == ["kore-app"], "the phone kept its list while away")
            await w.step("the phone app opens again", .event("phone restart"), until: { pixel.rows.first?.glyph == "●" && names().isEmpty }) { pixel.restart() }
            await w.step("a window opens with the phone back", .event("window"), until: { names() == ["site"] }) { desk.openWindow("site") }
            await w.expectSettled(boxes: [], phones: [pixel])
        }
    }
}
