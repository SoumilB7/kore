import Foundation
import KoreCore
@testable import LinkProtocol
@testable import src
import Synchronization
import Testing

@testable import KoreLink
@testable import KoreUI

/// A phone client that counts the bytes it was sent and keeps them decoded.
final class CountedClient: Sendable {
    let queue = DispatchQueue(label: "test.counted")
    private let kept = Mutex<[(Int, LinkMessage)]>([])

    var sent: [(bytes: Int, message: LinkMessage)] { queue.sync {}; return kept.withLock { $0.map { ($0.0, $0.1) } } }

    @MainActor
    func make() -> LinkFeed.Client {
        let sink = LinkSink(queue: queue) { [self] data in
            if let message = try? LinkMessage.decode(data) { kept.withLock { $0.append((data.count, message)) } }
        }
        return LinkFeed.Client(sink: sink, full: false, phone: true)
    }
}

/// 0.3.14 (§7b, bandwidth RCA #7): a phone back on screen with its chats followed (10 asked; the
/// Mac keeps `followMax`, 8) takes the meta it missed and the chat it looks at; each other chat
/// comes when it looks at it, from its tx cursor (only what changed while it was away), not every
/// followed chat at once. The Mac's link (`LinkFeed`, whose projector sends a chat it already has
/// as a delta); the bytes before and after are printed.
@MainActor
@Suite("phone back on the Mac's link", .serialized, .timeLimit(.minutes(1)))
struct PhoneBackFeedTests {
    func history(_ chat: Int, turns: Int) -> [ChatEvent] {
        (0..<turns).flatMap { turn -> [ChatEvent] in
            let id = "c\(chat)t\(turn)"
            return [
                .userMessage(text: "Question \(turn) " + String(repeating: "word ", count: 20), attachments: [], id: "u-\(id)"),
                .turnStarted(id, origin: .user, at: .now),
                .text("a-\(id)", .answer, String(repeating: "An answer with `code` and prose. ", count: 20)),
                .turnFinished(id, .completed, duration: .seconds(3)),
            ]
        }
    }

    /// The chats a stretch of what was sent carries transcript for (a page or a delta).
    func txChats(_ messages: ArraySlice<(bytes: Int, message: LinkMessage)>) -> [String] {
        messages.compactMap { _, message in
            switch message {
            case .txPage(let chatId, _, _, _, _): chatId
            case .txDelta(let delta): delta.chatId
            default: nil
            }
        }
    }

    @Test func aPhoneBackOnScreenTakesTheChatItLooksAtAndTheOthersWhenItLooks() throws {
        let source = CountingSource()
        let feed = LinkFeed(source: source, taps: false)
        var chats: [Chat] = []
        for i in 0..<10 {
            let chat = try source.add()
            chat.transcript.apply(.replayed(history(i, turns: 12)))
            chats.append(chat)
        }
        let phone = CountedClient()
        let client = phone.make()
        feed.attach(client)
        feed.tick()
        for chat in chats { feed.follow(client, chat.id.uuidString, last: 60) }
        feed.tick()
        let followed = Array(chats.suffix(LinkFeed.followMax))
        #expect(Set(txChats(phone.sent[...])) == Set(followed.map(\.id.uuidString)))
        let onePage = phone.sent.filter { if case .txPage = $0.message { true } else { false } }.map(\.bytes).max() ?? 0
        // Away: every chat says one more thing.
        feed.presence(client, onScreen: false)
        for (i, chat) in chats.enumerated() {
            // What Kore's tap marks (`LinkTaps`, off for a test's feed): the first entry changed.
            chat.transcript.linkDirtyFrom = chat.transcript.entries.count
            chat.transcript.apply(.turnStarted("late-\(i)", origin: .user, at: .now))
            chat.transcript.apply(.text("late-a-\(i)", .answer, String(repeating: "one more line, a longer answer. ", count: 30)))
            chat.transcript.apply(.turnFinished("late-\(i)", .completed, duration: .seconds(1)))
        }
        feed.tick()
        let away = phone.sent.count
        // Back, looking at the first chat: its page, and no other chat's.
        feed.presence(client, onScreen: true, chat: followed[0].id.uuidString)
        feed.tick()
        let back = phone.sent[away...]
        let bytes = back.map(\.bytes).reduce(0, +)
        print("phone back, \(followed.count) followed (Mac): \(bytes) B (one page \(onePage) B)")
        #expect(txChats(back) == [followed[0].id.uuidString], "\(txChats(back))")
        // Looking at another: what it changed meanwhile only, by its cursor.
        let looked = phone.sent.count
        feed.presence(client, onScreen: true, chat: followed[3].id.uuidString)
        feed.tick()
        let caught = phone.sent[looked...]
        print("then one more looked at (Mac): \(caught.map(\.bytes).reduce(0, +)) B")
        #expect(txChats(caught) == [followed[3].id.uuidString], "\(txChats(caught))")
        if case .txDelta(let delta)? = caught.first(where: { if case .txDelta = $0.message { true } else { false } })?.message {
            // The late turn's entries only (its answer), not the chat's earlier ones.
            #expect(!delta.upserts.isEmpty && delta.upserts.count <= 3, "\(delta.upserts.map { "\($0.kind) \(($0.text ?? "").prefix(20))" })")
            #expect(delta.upserts.allSatisfy { !($0.text ?? "").hasPrefix("Question") && !($0.text ?? "").hasPrefix("An answer") }, "\(delta.upserts.map { ($0.text ?? "").prefix(20) })")
        }
        #expect(caught.map(\.bytes).reduce(0, +) < onePage / 4)
        // Looked at again: nothing more.
        let again = phone.sent.count
        feed.presence(client, onScreen: true, chat: followed[3].id.uuidString)
        feed.tick()
        #expect(txChats(phone.sent[again...]).isEmpty)
        feed.detach(client)
    }
}
