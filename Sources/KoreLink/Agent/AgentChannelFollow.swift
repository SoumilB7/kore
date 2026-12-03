import AgentTools
import AppKit
import Darwin
import Foundation
import HostClient
import KoreCore
import KoreUI
import LinkProtocol
import src
import Tailnet

/// `tx.follow` on the channel (`AgentTools` Reads): a chat's changes, sent as they come.
extension AgentChannel {
    // MARK: Following

    func follow(_ chat: Chat, _ id: String, _ args: AgentArgs, _ client: Client) {
        let chatId = chat.id.uuidString
        let entries = chat.transcript.entries
        let count = min(max(args.last ?? AgentReads.page, 0), AgentReads.pageMax)
        var follow = Client.Follow(id: id, state: AgentReads.state(chat))
        for e in entries.suffix(AgentReads.followWindow) { follow.marks[e.id] = AgentReads.mark(e) }
        client.follows[chatId] = follow
        let rows = entries.suffix(count).map { AgentReads.row($0, folder: chat.folder) }
        send(client, AgentResult(id: id, ok: true, data: AgentRows(chat: chatId, rows: rows, more: entries.count > count)))
        followsChanged()
    }

    /// The taps are on exactly while some caller follows a chat.
    func followsChanged() {
        let following = AgentChannel.current === self && clients.values.contains { !$0.follows.isEmpty || !$0.waits.isEmpty }
        AgentTaps.on = following
        AgentTaps.event = following ? { chat, _ in AgentChannel.current?.noted(chat) } : nil
        if !following { dirty = [] }
    }

    private func noted(_ chat: Chat) {
        let id = chat.id.uuidString
        guard clients.values.contains(where: { $0.follows[id] != nil || $0.waits[id] != nil }) else { return }
        dirty.insert(id)
        guard !flushDue else { return }
        flushDue = true
        // Events come in bursts while a turn streams: one look per tenth of a second.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in
            MainActor.assumeIsolated {
                self?.flushDue = false
                self?.flush()
            }
        }
    }

    /// Each followed chat that changed: its new and changed rows, and its status if it moved.
    private func flush() {
        guard AgentChannel.current === self, !dirty.isEmpty else { return }
        let ids = dirty
        dirty = []
        // A wait ends when its chat's turn does, or a card asks.
        let open = AgentReads.chatsByID()
        for client in clients.values where !client.waits.isEmpty {
            for chatId in ids {
                guard let wait = client.waits[chatId], let chat = open[chatId], AgentReads.state(chat) != "working" else { continue }
                client.waits[chatId] = nil
                waited(client, wait.id, chat, timedOut: false)
            }
        }
        for client in clients.values where !client.follows.isEmpty {
            let readable = AgentReads.readable(own: client.chat)
            for chatId in ids {
                guard var follow = client.follows[chatId] else { continue }
                guard let chat = readable.first(where: { $0.id.uuidString == chatId }) else {
                    send(client, AgentEvent(id: follow.id, chat: chatId, event: "gone"))
                    client.follows[chatId] = nil
                    continue
                }
                let state = AgentReads.state(chat)
                // The marks are what this caller was sent: a row still growing keeps its old one.
                var marks: [UUID: Int] = [:]
                for e in chat.transcript.entries.suffix(AgentReads.followWindow) {
                    let mark = AgentReads.mark(e)
                    if follow.marks[e.id] != mark, AgentReads.settled(e) || state != "working" {
                        send(client, AgentEvent(id: follow.id, chat: chatId, event: "row", row: AgentReads.row(e, folder: chat.folder)))
                        marks[e.id] = mark
                    } else {
                        marks[e.id] = follow.marks[e.id]
                    }
                }
                follow.marks = marks
                if state != follow.state {
                    follow.state = state
                    send(client, AgentEvent(id: follow.id, chat: chatId, event: "state", state: state))
                }
                client.follows[chatId] = follow
            }
        }
        followsChanged()
    }
}
