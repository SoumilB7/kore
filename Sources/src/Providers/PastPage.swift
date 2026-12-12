import Foundation
import KoreCore

package struct PastPage: Sendable {
    package let events: [ChatEvent]
    package let more: Bool

    package init(events: [ChatEvent], more: Bool) {
        self.events = events
        self.more = more
    }

    @Sendable
    static func claude(_ id: String, folder: URL) async -> PastPage? {
        await claude(ClaudeTranscript(sessionId: id, in: folder), id: id, folder: folder)
    }

    static let claudeTurns = 10

    static func claude(_ reader: ClaudeTranscript, id: String, folder: URL) async -> PastPage? {
        let (page, more) = await Task.detached(priority: .userInitiated) { () -> (ClaudeHistory.Page, Bool) in
            if let latest = reader.latest(), latest.from > 0 { return (latest.page, true) }
            let page = reader.page(userTurns: claudeTurns)
            return (page, page.earlier != nil)
        }.value
        guard !page.messages.isEmpty else { return nil }
        let replayed = await ClaudeTranslator.replayed(page.messages, folder: folder, sessionId: id)
        return PastPage(events: replayed.events, more: more)
    }

    static let codexTurns = 10

    @Sendable
    static func codex(_ id: String, folder: URL) async -> PastPage? {
        guard let server = try? await CodexAppServer.start(cwd: folder) else { return nil }
        defer { Task { await server.close() } }
        let thread = try? await server.request("thread/read", ["threadId": .string(id), "includeTurns": false])["thread"]
        var turns: [JSONValue]
        var more: Bool
        let params: JSONValue = [
            "threadId": .string(id), "sortDirection": "desc", "limit": .number(Double(codexTurns)), "itemsView": "full",
        ]
        if let listed = try? await server.request("thread/turns/list", params) {
            turns = (listed["data"]?.array ?? []).reversed()
            more = listed["nextCursor"]?.string != nil
        } else if let whole = try? await server.request("thread/read", ["threadId": .string(id), "includeTurns": true]) {
            let all = whole["thread"]?["turns"]?.array ?? []
            turns = Array(all.suffix(codexTurns))
            more = all.count > turns.count
        } else {
            return nil
        }
        return await codex(turns, more: more, rollout: thread?["path"]?.string, folder: folder)
    }

    static func codex(_ turns: [JSONValue], more: Bool, rollout path: String?, folder: URL) async -> PastPage? {
        guard !turns.isEmpty else { return nil }
        var rollout = CodexRollout()
        if let path {
            let wanted = turns.map { CodexRolloutReader.Turn(id: $0["id"]?.string ?? "", start: CodexTranslator.date($0["startedAt"])) }
            rollout = await Task.detached(priority: .userInitiated) {
                var reader = CodexRolloutReader(path: path)
                return reader.read(wanted)
            }.value
        }
        let replayed = await CodexTranslator.replayed(turns, rollout: rollout, folder: folder)
        return PastPage(events: replayed.events, more: more)
    }
}
