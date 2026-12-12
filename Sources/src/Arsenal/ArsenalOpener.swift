import Foundation

package struct ArsenalOpener: Codable, Equatable, Sendable {
    package var by: String
    package var turn: String?

    package init(by: String, turn: String?) {
        self.by = by
        self.turn = turn
    }
}

package struct ArsenalDeed: Equatable, Sendable {
    package enum Kind: String, CaseIterable, Sendable { case message, close, rename, model, mode, remind }

    package var turn: String
    package var kind: Kind

    package init(turn: String, kind: Kind) {
        self.turn = turn
        self.kind = kind
    }
}

extension Chat {
    static func turnKey(_ entry: TranscriptLog.Entry) -> String { entry.source ?? entry.id.uuidString }

    package var arsenalTurn: String? {
        transcriptView.entries.last { ($0.kind == .user || $0.kind == .peer) && !$0.inTurn }.map(Self.turnKey)
    }

    func turnsCut(from entry: TranscriptLog.Entry) -> Set<String> {
        let entries = transcriptView.entries
        guard let start = entries.firstIndex(where: { $0.id == entry.id }) else { return [] }
        return Set(entries[start...].filter { ($0.kind == .user || $0.kind == .peer) && !$0.inTurn }.map(Self.turnKey))
    }

    func rollbackEntry(message id: String?, text: String) -> TranscriptLog.Entry? {
        let entries = transcriptView.entries.filter { ($0.kind == .user || $0.kind == .peer) && !$0.inTurn }
        if let id { return entries.last { $0.source == id } }
        return entries.last { $0.text == text }
    }

    package func arsenalDid(_ kind: ArsenalDeed.Kind) {
        guard let turn = arsenalTurn else { return }
        arsenalDeeds.append(ArsenalDeed(turn: turn, kind: kind))
        if arsenalDeeds.count > 500 { arsenalDeeds.removeFirst(arsenalDeeds.count - 500) }
    }

    func stillDoneLine(from entry: TranscriptLog.Entry) -> String? {
        let entries = transcriptView.entries
        guard let start = entries.firstIndex(where: { $0.id == entry.id }) else { return nil }
        return Self.stillDoneLine(tools: entries[start...].filter { $0.kind == .tool }, deeds: arsenalDeeds.filter { turnsCut(from: entry).contains($0.turn) })
    }

    static func stillDoneLine(tools: [TranscriptLog.Entry], deeds: [ArsenalDeed]) -> String? {
        var commits = 0
        var pushes = 0
        for tool in tools where tool.done && !tool.isError && !tool.stopped && ["Bash", "Run"].contains(tool.toolName ?? "") {
            let command = tool.input ?? tool.text
            commits += gitRuns("commit", in: command)
            pushes += gitRuns("push", in: command)
        }
        let count = { (kind: ArsenalDeed.Kind) in deeds.filter { $0.kind == kind }.count }
        let parts: [(Int, String, String)] = [
            (commits, "commit", "commits"), (pushes, "push", "pushes"),
            (count(.message), "message to another chat", "messages to other chats"), (count(.close), "tab closed", "tabs closed"),
            (count(.rename), "chat renamed", "chats renamed"), (count(.model), "model change", "model changes"),
            (count(.mode), "mode change", "mode changes"), (count(.remind), "reminder set", "reminders set"),
        ]
        let said = parts.filter { $0.0 > 0 }.map { "\($0.0) \($0.0 == 1 ? $0.1 : $0.2)" }
        return said.isEmpty ? nil : "Still done: " + said.joined(separator: ", ")
    }

    static func gitRuns(_ verb: String, in command: String) -> Int {
        let commands = command.split(whereSeparator: { ";&|\n".contains($0) })
        var runs = 0
        for part in commands {
            var words = part.split(whereSeparator: { $0.isWhitespace || "()".contains($0) }).map(String.init)
            while let first = words.first, first.contains("="), !first.hasPrefix("-") { words.removeFirst() }
            guard let first = words.first, first == "git" || first.hasSuffix("/git") else { continue }
            var next = 1
            while next < words.count, words[next].hasPrefix("-") {
                next += ["-C", "-c", "--git-dir", "--work-tree"].contains(words[next]) ? 2 : 1
            }
            if next < words.count, words[next] == verb { runs += 1 }
        }
        return runs
    }

    @MainActor package static var arsenalRolledBack: ((_ chat: Chat, _ cut: Set<String>) -> [Chat])?

    func afterRollback(cut: Set<String>, stillDone: String?) {
        guard !cut.isEmpty else { return }
        arsenalRolledBack(cut)
        if let stillDone { note(stillDone) }
        arsenalDeeds.removeAll { cut.contains($0.turn) }
        rolledBackHere?(cut)
        rollbackOrphans = Self.arsenalRolledBack?(self, cut) ?? []
    }

    package var rollbackOrphansLine: String? {
        let working = rollbackOrphans.filter { !$0.closed }
        guard !working.isEmpty else { return nil }
        return working.count == 1 ? "1 chat it opened is still working" : "\(working.count) chats it opened are still working"
    }

    package func stopRollbackOrphans() {
        for chat in rollbackOrphans where !chat.closed { chat.stop() }
        rollbackOrphans = []
    }

    package func keepRollbackOrphans() { rollbackOrphans = [] }
}
