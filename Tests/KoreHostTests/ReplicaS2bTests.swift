import Foundation
import KoreCore
import Testing

@testable import KoreHost
@testable import LinkProtocol
@testable import src

extension StreamTests {
    func said(_ client: StreamClient, _ id: String, _ kind: ControlKind, _ args: ControlArgs) async throws -> LinkMessage.Result {
        client.socket.send(.cmd(id: id, .control(kind, args)))
        var found: LinkMessage.Result?
        try await until {
            found = client.frames.lazy.compactMap { data -> LinkMessage.Result? in
                if case .result(let result)? = try? LinkMessage.decode(data), result.id == id { return result }
                return nil
            }.first
            return found != nil
        }
        return found!
    }

    @Test func aBoxWindowsTabIsTheOneItsMacShows() async throws {
        let (rig, grant, first) = try rig(StreamStandIn())
        defer { rig.finish() }
        let folder = rig.folder.path
        let windowId = HostDaemon.windowID(folder)
        let last = try #require(rig.host.newChat(folder: folder, provider: "claude", modelId: "haiku"))
        func window() -> LinkWindow? { rig.host.windows.first { $0.id == windowId } }
        func shows(_ chatId: String?) -> ControlArgs {
            var args = ControlArgs()
            args.windowId = windowId
            args.chatId = chatId
            return args
        }
        func select(_ chatId: String) -> ControlArgs {
            var args = ControlArgs()
            args.chatId = chatId
            return args
        }
        #expect(window()?.activeTabId == "t_" + last.id && window()?.shownOn == nil)
        #expect(rig.host.welcome(control: .full).caps.contains(WindowShown.cap))

        let phoneGrant = try GrantStore(rig.paths.grants).allow("phone", control: .act, socket: rig.paths.socket)
        let phone = try await StreamClient(rig, grant: phoneGrant, caps: nil)
        defer { phone.close() }
        let none = try await said(phone, "s0", .chatSelect, select(first.id))
        #expect(!none.ok && none.message == WindowShown.noMac, "\(none)")
        #expect(try await said(phone, "p0", .windowShown, shows(first.id)).code == .deniedControl)

        let mac = try await StreamClient(rig, grant: grant, caps: [LinkMessage.Client.boxOpeners, LinkMessage.Client.deviceIds])
        defer { mac.close() }
        #expect(try await said(mac, "m1", .windowShown, shows(first.id)).ok)
        #expect(window()?.activeTabId == "t_" + first.id && window()?.shownOn == "laptop")
        #expect(rig.host.agentWindows(last).first { $0.folder?.hasSuffix(":" + (window()?.path ?? "")) == true }?.selected == AgentRefs.short(first.id))
        try await until {
            phone.frames.contains { data in
                if case .delta(_, let windows?, _, _, _, _)? = try? LinkMessage.decode(data) { return windows.contains { $0.shownOn == "laptop" } }
                return false
            }
        }

        #expect(try await said(phone, "s1", .chatSelect, select(last.id)).ok)
        try await until {
            mac.frames.contains { (try? JSONDecoder().decode(WindowShown.Select.self, from: $0)) == WindowShown.Select(windowId: windowId, chatId: last.id) }
        }
        #expect(window()?.activeTabId == "t_" + first.id)
        #expect(try await said(mac, "m2", .windowShown, shows(last.id)).ok)
        #expect(window()?.activeTabId == "t_" + last.id)

        #expect(try await said(mac, "m3", .windowShown, shows(nil)).ok)
        #expect(window()?.shownOn == nil)
        #expect(try await said(mac, "m4", .windowShown, shows(first.id)).ok && window()?.shownOn == "laptop")
        mac.close()
        try await until { window()?.shownOn == nil }
        #expect(window()?.activeTabId == "t_" + last.id)
    }
}
