import Foundation
import KoreCore
import Testing

@testable import KoreHost
@testable import LinkProtocol
@testable import src

extension HostArsenalTests {
    @Test func aBoxNamesItsChatsAndWindowsByItsDeviceId() async throws {
        let made = Made()
        let (rig, hc, target) = try rig(made)
        defer { rig.finish() }
        rig.host.arsenalSaid("drive", hc)
        let me = try caller(rig, hc)
        let device = try #require(rig.host.deviceId)
        #expect(UUID(uuidString: device) != nil && device == device.lowercased())
        #expect(BoxIdentity.load(rig.paths)?.device.uuidString.lowercased() == device)

        let who = await ask("kore_whoami", me, socket: rig.paths.agentSocket.path)
        #expect(who.ok, "\(who.text)")
        #expect((Self.data(who.text)["caller"] as? [String: Any])?["device"] as? String == device)

        let listed = await ask("kore_list_chats", me, socket: rig.paths.agentSocket.path)
        let data = Self.data(listed.text)
        let rows = data["chats"] as? [[String: Any]] ?? []
        #expect(rows.count >= 2 && rows.allSatisfy { $0["device"] as? String == device }, "\(rows)")
        #expect(rows.contains { $0["id"] as? String == target.id })
        let windows = data["windows"] as? [[String: Any]] ?? []
        #expect(!windows.isEmpty && windows.allSatisfy { $0["device"] as? String == device }, "\(windows)")
    }
}

extension HostArsenalTests {
    @Test func aCallForAMacNeverGoesToTheLastOneLinked() async throws {
        let made = Made()
        let (rig, hc, _) = try rig(made)
        defer { rig.finish() }
        let me = try caller(rig, hc)
        let socket = rig.paths.agentSocket.path
        func route() -> String {
            switch rig.host.toolRoute(hc) {
            case .one(let mac): mac.shownName
            case .none: "none"
            case .several(let macs): macs.map(\.shownName).sorted().joined(separator: ",")
            }
        }
        #expect(route() == "none")
        let laptop = try GrantStore(rig.paths.grants).allow("laptop", control: .full, socket: rig.paths.socket)
        let a = try await StreamClient(rig, grant: laptop, caps: [LinkMessage.Client.boxOpeners, LinkMessage.Client.deviceIds])
        defer { a.close() }
        #expect(route() == "laptop")
        let desk = try GrantStore(rig.paths.grants).allow("desk", control: .full, socket: rig.paths.socket)
        let b = try await StreamClient(rig, grant: desk, caps: [LinkMessage.Client.boxOpeners, LinkMessage.Client.deviceIds])
        defer { b.close() }
        #expect(route() == "desk,laptop")
        let shown = await ask("kore_show_tab", me, socket: socket, ["chat": AgentRefs.short(hc.id)])
        #expect(!shown.ok && shown.text == HostDaemon.severalMacsLine(["laptop", "desk"]), "\(shown.text)")
        #expect(![a, b].contains { $0.frames.contains { StreamWire.type($0) == BoxToolCall.type } })
        b.send(ChatFollow(chatId: hc.id, after: nil, log: nil))
        try await until { route() == "desk" }
        a.send(ChatFollow(chatId: hc.id, after: nil, log: nil))
        try await until { route() == "desk,laptop" }
        var args = ControlArgs()
        args.windowId = HostDaemon.windowID(hc.record.folder)
        args.chatId = hc.id
        a.socket.send(.cmd(id: "w1", .control(.windowShown, args)))
        try await until { route() == "laptop" }
    }
}
