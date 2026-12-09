import Foundation
import KoreCore
import Testing

@testable import KoreHost
@testable import LinkProtocol
@testable import src

/// 0.3.14 (§7b, bandwidth RCA #7): a phone back on screen with 10 chats followed takes what it
/// missed of the chats' metas (a catch-up, S4a) and the page of the chat it looks at (`lookingAt`); each other chat that
/// changed comes when it looks at it, as one `tx.delta` on its tx cursor, never a page per
/// followed chat. Off screen it hears attention only. The box's link; bytes printed.
@Suite("phone back on a box", .serialized, .timeLimit(.minutes(1)))
@MainActor
struct PhoneBackBoxTests {
    func seed(_ backend: FloodStandIn, _ chat: Int) {
        for turn in 0..<12 {
            let id = "c\(chat)t\(turn)"
            backend.sink.yield(.userMessage(text: "Question \(turn) " + String(repeating: "word ", count: 20), attachments: [], id: "u-\(id)"))
            backend.sink.yield(.turnStarted(id, origin: .user, at: .now))
            backend.sink.yield(.text("a-\(id)", .answer, String(repeating: "An answer with `code` and prose. ", count: 20)))
            backend.sink.yield(.turnFinished(id, .completed, duration: .seconds(3)))
        }
    }

    func roundTrip(_ client: Client, _ id: String) async throws {
        client.socket.send(.cmd(id: id, .control(.foldersList, ControlArgs())))
        try await until { client.got.contains { if case .result(let r) = $0 { r.id == id } else { false } } }
    }

    func tx(_ messages: ArraySlice<LinkMessage>) -> (pages: [String], deltas: [String]) {
        var pages: [String] = [], deltas: [String] = []
        for message in messages {
            switch message {
            case .txPage(let chatId, _, _, _, _): pages.append(chatId)
            case .txDelta(let delta): deltas.append(delta.chatId)
            default: break
            }
        }
        return (pages, deltas)
    }

    @Test func aPhoneBackOnScreenTakesTheChatItLooksAtAndTheOthersWhenItLooks() async throws {
        let rig = try HostRig()
        defer { rig.finish() }
        try rig.host.start()
        var backends: [FloodStandIn] = []
        rig.host.services.backend = { _, _ in
            let made = FloodStandIn()
            backends.append(made)
            return made
        }
        let grant = try GrantStore(rig.paths.grants).allow("phone", control: .act, socket: rig.paths.socket)
        var chats: [HostChat] = []
        for i in 0..<10 {
            let hc = try #require(rig.host.newChat(folder: rig.folder.path, provider: "claude", modelId: nil))
            await hc.live(services: rig.host.services).start()
            seed(try #require(backends.last), i)
            chats.append(hc)
        }
        for hc in chats { try await until { hc.entries.count >= 24 } }
        let client = try Client(rig.paths.socket)
        try await until { !client.got.isEmpty }
        client.hello(grant: grant)
        try await until { client.got.contains { if case .attnState = $0 { true } else { false } } }
        for hc in chats { client.socket.send(.txOpen(chatId: hc.id, last: 60)) }
        try await until { tx(client.got[...]).pages.count == 10 }
        func isPage(_ data: Data) -> Bool { if case .txPage? = try? LinkMessage.decode(data) { true } else { false } }
        let onePage = client.raws.filter(isPage).map(\.count).max() ?? 0
        // Away: every chat says one more thing; it hears none of it.
        client.socket.send(.presence(onScreen: false, chatId: nil))
        try await roundTrip(client, "p")
        let away = client.got.count
        for (i, backend) in backends.enumerated() { backend.sink.yield(.text("late-\(i)", .answer, "one more line")) }
        for hc in chats { try await until { hc.entries.contains { $0.text?.contains("one more line") == true } } }
        try await roundTrip(client, "q")
        #expect(tx(client.got[away...]) == ([], []))
        // Back, looking at the first chat: the snapshot and its page, no other chat's.
        let mark = client.got.count, rawMark = client.raws.count
        client.socket.send(.presence(onScreen: true, chatId: chats[0].id))
        try await roundTrip(client, "r")
        let bytes = client.raws[rawMark...].map(\.count).reduce(0, +)
        print("phone back, 10 followed (box): \(bytes) B (one page \(onePage) B)")
        #expect(tx(client.got[mark...]) == ([chats[0].id], []), "\(tx(client.got[mark...]))")
        // What it missed of the chats' metas: a catch-up from the revision it was last sent (S4a).
        #expect(client.got[mark...].contains { if case .delta(_, _, _, _, _, _?) = $0 { true } else { false } })
        #expect(!client.got[mark...].contains { if case .snapshot = $0 { true } else { false } })
        // Looking at another: one delta of what it changed meanwhile, on its cursor.
        let looked = client.got.count, rawLooked = client.raws.count
        client.socket.send(.presence(onScreen: true, chatId: chats[3].id))
        try await roundTrip(client, "s")
        #expect(tx(client.got[looked...]) == ([], [chats[3].id]), "\(tx(client.got[looked...]))")
        let delta = client.got[looked...].compactMap { if case .txDelta(let d) = $0 { d } else { nil } }.first
        #expect(delta.map { $0.upserts.count <= 2 && $0.upserts.contains { $0.text?.contains("one more line") == true } } == true)
        let caught = client.raws[rawLooked...].map(\.count).reduce(0, +)
        print("then chat 3 looked at (box): \(caught) B")
        #expect(caught < onePage / 4)
        // Looked at again: nothing more.
        let again = client.got.count
        client.socket.send(.presence(onScreen: true, chatId: chats[3].id))
        try await roundTrip(client, "t")
        #expect(tx(client.got[again...]) == ([], []))
    }
}
