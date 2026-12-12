import Foundation
import HostClient
import LinkProtocol
import Testing

@testable import KoreUI

@MainActor
struct BoxWelcomeTests {
    @Test func theSwitcherShowsABoxAndThisMac() {
        var state = WelcomeSwitch()
        state.show("mybox")
        #expect(state.place == "mybox")
        state.show(nil)
        #expect(state.place == nil)
        state.show("other")
        state.removed("mybox")
        #expect(state.place == "other")
        state.removed("other")
        #expect(state.place == nil)
        state.adding = "new"
        state.show("new")
        #expect(state.adding == nil && state.place == "new")
    }

    private static func fake() -> BoxExplorerTests.FakeBox {
        let box = BoxExplorerTests.FakeBox()
        box.folders["/home/me"] = [
            FileEntry(name: "Code", kind: .dir), FileEntry(name: "data", kind: .link, dir: true), FileEntry(name: "notes.txt", kind: .file),
        ]
        box.folders["/home/me/Code"] = [FileEntry(name: "app", kind: .dir), FileEntry(name: "web", kind: .dir)]
        box.folders["/home/me/Code/app"] = []
        box.refusals["/home"] = "Outside your home and the folders this box serves."
        return box
    }

    @Test func theBrowserStartsHomeGoesInAndUpAndOpensWhatsLit() async {
        let box = Self.fake()
        let browser = BoxFolderBrowserModel(source: box)
        await browser.start()
        #expect(browser.path == "/home/me")
        #expect(browser.home == "/home/me")
        #expect(browser.folders.map(\.name) == ["Code", "data"])
        #expect(browser.crumbs.map(\.name) == ["home", "me"])
        browser.step(1)
        browser.step(1)
        browser.step(1)
        #expect(browser.lit == "data")
        browser.step(-1)
        #expect(browser.target(typed: "/home/me") == "/home/me/Code")
        await browser.enter()
        #expect(browser.path == "/home/me/Code")
        #expect(browser.lit == nil)
        #expect(browser.target(typed: "/home/me/Code") == "/home/me/Code")
        await browser.up()
        #expect(browser.path == "/home/me")
        #expect(browser.lit == "Code")
        await browser.up()
        #expect(browser.path == "/home/me")
        #expect(browser.problem == "Outside your home and the folders this box serves.")
        await browser.go("~/Code/app")
        #expect(browser.path == "/home/me/Code/app")
        #expect(browser.target(typed: "/srv/site") == "/srv/site")
        #expect(browser.target(typed: "~/Code") == "/home/me/Code")
    }

    @Test func newFolderIsMadeHereAndLit() async {
        let box = Self.fake()
        let browser = BoxFolderBrowserModel(source: box)
        await browser.start()
        box.folders["/home/me"]?.insert(FileEntry(name: "made", kind: .dir), at: 0)
        await browser.newFolder("made")
        #expect(browser.lit == "made")
        await browser.newFolder("a/b")
        #expect(browser.problem != nil)
    }

    @Test func theDisconnectCardSaysWhatToDo() {
        let box = BoxBinding(alias: "testbox-offline", folder: "/home/me/app")
        #expect(BoxOfflineDialog.line(box) == "testbox-offline disconnected")
        #expect(BoxOfflineDialog.note(box)?.action == nil || BoxOfflineDialog.note(box)?.action == .tryAgain)
    }
}
