import Foundation
@testable import HostClient
import KoreCore
import KoreNet
import KoreTrust
@testable import LinkProtocol
import Testing

/// 0.3.14 (frame compression): over KoreNet no link message can come before the box's welcome and
/// snapshot, so this Mac says it reads deflated frames in the session's hello; a box that offers
/// it deflates them from the first frame. In "korenet on the Mac": its rigs share the switch.
extension NetLinkTests {
    @Test func aKoreNetLinkSaysItReadsDeflatedFramesInItsHello() async throws {
        let root = netScratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let defaults = suite()
        let secrets = MemorySecrets()
        let identity = try MacIdentity.loadOrCreate(secrets: secrets, defaults: defaults)
        let box = FakeNetBox(root: root)
        try box.allow(mac: identity.device, key: identity.signer.publicKey)
        let own = FakeTailnet()
        own.addBox(key: box.nodeKey)
        own.held.withLock { $0.dial = { _ in try box.accept(.tailnet) } }
        let id = box.device.uuidString.lowercased()
        let directory = NodeDirectory(defaults: defaults)
        directory.upsert(.init(
            device: box.device, name: "box-1", ssh: nil, nodeKey: box.nodeKey, identityKey: box.identity.publicKey, enrolled: true, rekeyed: true, on: true))
        let support = root.appendingPathComponent("Kore")
        try DeviceBook(url: support.appendingPathComponent("net/devices.json")).update { $0 = [box.pinned] }
        let connection = HostConnection(alias: id, cache: HostCache(alias: id, root: support.appendingPathComponent("hosts")))
        connection.sleep = VirtualClock().sleep
        let (switcher, settled) = netSwitch(defaults, root: root, directory: directory, connections: { [connection] }) {
            fakeEnv(.missing(.absent), sidecar: own, box: box, root: root, defaults: defaults, calls: EnvCalls(), secrets: secrets)
        }
        connection.router = switcher
        switcher.set(true)
        #expect(await arrives(settled) { $0 == "chose" })
        connection.retain()
        #expect(await holds { connection.isOnline && connection.route == .net })
        #expect(box.hello(0)?.linkCaps == [LinkZip.cap] && box.hello(0)?.service == "link")
        connection.release()
        switcher.set(false)
    }
}
