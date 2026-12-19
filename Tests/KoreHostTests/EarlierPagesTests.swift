import Foundation
import KoreCore
import Testing

@testable import KoreHost
@testable import LinkProtocol
@testable import src

@Suite("kore-host, earlier conversation pages", .serialized)
@MainActor
struct EarlierPagesTests {
    struct Phone {
        var byId: [String: LinkEntry] = [:]
        var order: [String] = []
        var hasEarlier = false
        var held: [String] { order.filter { byId[$0] != nil } }

        mutating func apply(_ m: LinkMessage) {
            switch m {
            case .txPage(_, _, let entries, _, let earlier):
                byId = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
                order = entries.map(\.id)
                hasEarlier = earlier
            case .txDelta(let d):
                d.removed.forEach { byId[$0] = nil }
                d.upserts.forEach { byId[$0.id] = $0 }
                order = d.order ?? (order.filter { !d.removed.contains($0) } + d.upserts.map(\.id).filter { !order.contains($0) })
                if let earlier = d.hasEarlier { hasEarlier = earlier }
            default: break
            }
        }
    }

    @Test func eachTapAddsOlderEntriesWithoutLosingAnyAndReachesTheStartPast2000() async throws {
        let pad = String(repeating: "x", count: 1024)
        let events = (0..<2100).map { ChatEvent.userMessage(text: "m\($0) " + pad, attachments: [], id: "u\($0)") }
        let rig = try HostRig()
        try rig.host.start()
        rig.host.services.backend = { _, _ in StreamStandIn() }
        rig.sessions["claude"] = [SessionSummary(id: "long", agent: .claude, title: "Long", updated: .now)]
        rig.host.pastPage = { _, id, _ in id == "long" ? PastPage(events: events, more: false) : nil }
        defer { rig.finish() }
        var later: LinkMessage.Result?
        let now = rig.host.apply(
            .control(.historyOpen, ControlArgs(windowId: HostDaemon.windowID(rig.folder.path), provider: "claude", sessionId: "long")), id: "h",
            control: .act, reply: { later = $0 })
        if now == nil { try await until { later != nil } }
        let hc = try #require((now ?? later)?.chatId.flatMap(rig.host.chat))
        try await until { hc.entries.count == 2100 }

        let client = try await StreamClient(rig, grant: try GrantStore(rig.paths.grants).allow("phone-ish", control: .act, socket: rig.paths.socket))
        var phone = Phone()
        var seen = 0
        func next() async throws {
            try await until { client.frames.count > seen && client.frames[seen...].contains { Self.tx($0, hc.id) != nil } }
            for frame in client.frames[seen...] { if let m = Self.tx(frame, hc.id) { phone.apply(m) } }
            seen = client.frames.count
        }
        client.socket.send(.txOpen(chatId: hc.id, last: 60))
        try await next()
        #expect(phone.held.count == 60 && phone.hasEarlier)
        var taps = 0
        while phone.hasEarlier && taps < 40 {
            let before = phone.held
            client.socket.send(.txMore(chatId: hc.id, count: 600))
            try await next()
            taps += 1
            #expect(phone.held.count > before.count, "tap \(taps) brought nothing older")
            #expect(Array(phone.held.suffix(before.count)) == before, "tap \(taps) lost what the phone had")
        }
        #expect(phone.held == hc.entries.map(\.id))
        #expect(!phone.hasEarlier)
    }

    nonisolated static func tx(_ frame: Data, _ chatId: String) -> LinkMessage? {
        let m = try? LinkMessage.decode(frame)
        switch m {
        case .txPage(chatId, _, _, _, _)?: return m
        case .txDelta(let d)? where d.chatId == chatId: return m
        default: return nil
        }
    }
}
