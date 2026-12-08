import Foundation
import HostClient
import KoreCore
@testable import KoreHost
import LinkProtocol
import Testing

@testable import src

/// 0.3.14, D1: the Mac says the tab it shows in a box window, and a phone's "Show on the Mac"
/// there comes back to it, as in a Mac's own window.
@Suite("A box window's tab is the Mac's", .serialized)
@MainActor
struct WindowShownTests {
    @Test func theMacSaysItsTabAndHearsAPhonesSelect() async throws {
        let rig = try BoxRig()
        defer { rig.finish() }
        let connection = rig.connection()
        connection.retain()
        defer { connection.release() }
        #expect(await until { connection.isOnline })
        #expect(connection.caps.contains(WindowShown.cap))
        let first = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        let last = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
        let windowId = connection.windowId(of: rig.folder.path)
        #expect(windowId == HostDaemon.windowID(rig.folder.path))
        func window() -> LinkWindow? { rig.host.windows.first { $0.id == windowId } }

        var selected: [String] = []
        connection.onSelect(windowId) { selected.append($0) }
        connection.sayShown(windowId, chatId: first.id)
        #expect(await until { window()?.activeTabId == "t_" + first.id && window()?.shownOn != nil })

        // A phone's select: here, the chat's id.
        var args = ControlArgs()
        args.chatId = last.id
        let result = rig.host.apply(.control(.chatSelect, args), id: "s1", control: .act) { _ in }
        #expect(result?.ok == true, "\(String(describing: result))")
        #expect(await until { selected == [last.id] })

        // The window closes here: the box hears no Mac shows it.
        connection.onSelect(windowId, nil)
        connection.forgetShown(windowId)
        #expect(await until { window()?.shownOn == nil })
        #expect(rig.host.apply(.control(.chatSelect, args), id: "s2", control: .act) { _ in }?.message == WindowShown.noMac)
    }
}
