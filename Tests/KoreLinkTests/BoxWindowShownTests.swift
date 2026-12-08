import Foundation
import HostClient
import KoreCore
import LinkProtocol
import Testing

@testable import KoreHost
@testable import KoreUI
@testable import src

/// 0.3.14 S2b, a box window on the Mac against a kore-host in this process: the tab it shows is
/// the box window's active tab, and a phone's "Show on the Mac" selects it here, as in a Mac's own
/// window (D1); "Close on <box>" closes it on the box, where closing the window only hides it here
/// (D2). No CLI runs.
@MainActor
@Suite("box window shown and closed", .serialized)
struct BoxWindowShownTests {
    func until(_ seconds: Double = 10, _ condition: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    func chatId(_ tab: ChatTab) -> String? { (tab.chat?.services as? BoxChatServices)?.chatId }

    @Test func theMacsTabIsTheBoxWindowsAndClosingOnTheBoxIsItsOwn() async throws {
        let root = URL(fileURLWithPath: "/tmp/kbs-\(UUID().uuidString.prefix(6))")
        let app = root.appendingPathComponent("app")
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = HostPaths(environment: [
            "HOME": root.path, "XDG_STATE_HOME": root.appendingPathComponent("state").path,
            "XDG_RUNTIME_DIR": root.appendingPathComponent("run").path, "XDG_CONFIG_HOME": root.appendingPathComponent("config").path,
        ])
        try HostConfig(folders: [app.path]).save(paths.config)
        let host = HostDaemon.forTest(paths: paths)
        try host.start()
        defer { host.stop() }
        let grant = try GrantStore(paths.grants).allow("laptop", control: .full, socket: paths.socket)
        let first = try #require(host.newChat(folder: app.path, provider: "claude", modelId: nil, title: "First"))
        let second = try #require(host.newChat(folder: app.path, provider: "claude", modelId: nil, title: "Second"))

        let alias = "shown-\(UUID().uuidString.prefix(6))"
        let socket = paths.socket.path
        let connection = HostConnection(alias: alias, cache: HostCache(alias: alias, root: root.appendingPathComponent("cache"))) {
            MoveDaemonTransport(path: socket, grant: grant)
        }
        HostConnection.adopt(connection)
        let box = BoxBinding(alias: alias, folder: app.path)
        let window = Workspace(folder: box.folderURL, restore: false, box: box)
        box.workspace = window
        box.windowOpened()
        defer { box.windowClosed() }
        #expect(await until { Set(window.tabs.compactMap(chatId)) == [first.id, second.id] })
        let windowId = HostDaemon.windowID(app.path)
        func boxWindow() -> LinkWindow? { host.windows.first { $0.id == windowId } }

        // D1: the tab shown here is the box window's active one, named for this Mac.
        let firstTab = try #require(window.tabs.first { chatId($0) == first.id })
        window.select(firstTab)
        #expect(await until { boxWindow()?.activeTabId == "t_" + first.id && boxWindow()?.shownOn == "laptop" })
        // A phone's "Show on the Mac": the tab comes forward here.
        var args = ControlArgs()
        args.chatId = second.id
        #expect(host.apply(.control(.chatSelect, args), id: "s1", control: .act) { _ in }?.ok == true)
        #expect(await until { chatId(window.activeTab) == second.id })
        #expect(await until { boxWindow()?.activeTabId == "t_" + second.id })

        // D2: closed on the box, by the box's rules: its chats close there, and the window goes.
        #expect(window.boxName == NodeNames.name(alias))
        #expect(await window.closeOnBox(force: false) == .closed)
        #expect(host.isClosed(app.path) && host.chat(first.id) == nil && host.chat(second.id) == nil)
        #expect(boxWindow() == nil)
    }

    /// D2: a window on this Mac has no box to close on.
    @Test func aMacWindowHasNoBoxClose() async {
        let mac = Workspace(folder: URL(fileURLWithPath: "/tmp/kbs-mac-\(UUID().uuidString.prefix(6))"), restore: false)
        #expect(mac.boxName == nil)
        #expect(await mac.closeOnBox(force: false) == nil)
    }
}
