import Foundation
import KoreCore
import LinkProtocol
import Testing

@testable import KoreHost
@testable import src

extension MoveTests {
    @MainActor final class Ticks {
        var waits = 0
    }

    @Test func aPacedWatchSendsItsListNoFasterThanTheMacAsked() async throws {
        let rig = try Rig()
        defer { rig.host.finish() }
        let long = String(repeating: "x", count: 60)
        for i in 0..<3000 { try Data().write(to: rig.host.folder.appendingPathComponent("file-\(long)-\(i).txt")) }
        let gate = AsyncStream<Void>.makeStream()
        let ticks = Ticks()
        let tick = LinkClient.paceTick
        LinkClient.paceTick = {
            ticks.waits += 1
            for await _ in gate.stream { return }
        }
        defer { LinkClient.paceTick = tick }
        let client = try await StreamClient(rig.host, grant: rig.grant)
        defer { client.close() }
        var args = ControlArgs(folder: rig.host.folder.path)
        args.pace = 1
        client.socket.send(.cmd(id: "w", .control(.syncWatch, args)))
        func lists() -> [Data] { client.frames.filter { StreamWire.type($0) == "sync.changed" } }
        func all(_ frame: Data) -> Bool { String(decoding: frame, as: UTF8.self).contains("\"all\":true") }
        func last(_ frame: Data) -> Bool { all(frame) && !String(decoding: frame, as: UTF8.self).contains("\"more\":true") }
        try await until { ticks.waits == 1 && lists().contains(where: all) }
        let early = lists()
        #expect(ticks.waits == 1 && early.filter(all).count == 1 && !early.contains(where: last))
        gate.continuation.finish()
        try await until { lists().contains(where: last) }
        #expect(ticks.waits > 1)
    }
}
