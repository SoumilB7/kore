import Foundation

/// The chat whose agent opened a tab through Arsenal (kore_new_chat, kore_fork, kore_open_chat, a
/// send that woke a past chat), as a sub-agent of its own (the owner via Kore-main, 2026-11-30):
/// `by`, the opener's key (`Workspace.openerKey`: what names it across a relaunch), and `turn`,
/// the opener's turn it was opened in (`Chat.turnKey` of that turn's first message). Kept with
/// the tab; gone once the user takes the tab over (types in it, or moves it into a group of theirs).
package struct ArsenalOpener: Codable, Equatable, Sendable {
    package var by: String
    package var turn: String?

    package init(by: String, turn: String?) {
        self.by = by
        self.turn = turn
    }
}

/// Something a chat's agent did through Arsenal that a rollback doesn't take back, by the turn it
/// was done in: what the rollback's "Still done" line counts.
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
    /// What names a turn: its first message's id in the CLI's history (Kore's own id for one sent
    /// in this run), else the row's.
    static func turnKey(_ entry: TranscriptLog.Entry) -> String { entry.source ?? entry.id.uuidString }

    /// The turn this chat is in (or last was): its first message's key. Nil before any message.
    package var arsenalTurn: String? {
        transcriptView.entries.last { ($0.kind == .user || $0.kind == .peer) && !$0.inTurn }.map(Self.turnKey)
    }

    /// The turns a rollback to `entry` takes away: it and every turn after it, by their keys.
    func turnsCut(from entry: TranscriptLog.Entry) -> Set<String> {
        let entries = transcriptView.entries
        guard let start = entries.firstIndex(where: { $0.id == entry.id }) else { return [] }
        return Set(entries[start...].filter { ($0.kind == .user || $0.kind == .peer) && !$0.inTurn }.map(Self.turnKey))
    }

    /// The message a forwarded rollback goes back to (a box's chat, cut from the Mac): by its CLI id.
    func rollbackEntry(message id: String?, text: String) -> TranscriptLog.Entry? {
        let entries = transcriptView.entries.filter { ($0.kind == .user || $0.kind == .peer) && !$0.inTurn }
        if let id { return entries.last { $0.source == id } }
        return entries.last { $0.text == text }
    }

    /// Records what this chat's agent did in its current turn, for a rollback's "Still done".
    package func arsenalDid(_ kind: ArsenalDeed.Kind) {
        guard let turn = arsenalTurn else { return }
        arsenalDeeds.append(ArsenalDeed(turn: turn, kind: kind))
        // Bounded: a long chat's oldest go first.
        if arsenalDeeds.count > 500 { arsenalDeeds.removeFirst(arsenalDeeds.count - 500) }
    }

    /// The "Still done" line for a rollback to `entry`: what its cut turns did that Kore saw and
    /// that the rollback can't undo. Nil when nothing is known.
    func stillDoneLine(from entry: TranscriptLog.Entry) -> String? {
        let entries = transcriptView.entries
        guard let start = entries.firstIndex(where: { $0.id == entry.id }) else { return nil }
        return Self.stillDoneLine(tools: entries[start...].filter { $0.kind == .tool }, deeds: arsenalDeeds.filter { turnsCut(from: entry).contains($0.turn) })
    }

    /// From the cut turns' tool rows (finished, not failed or stopped) and Arsenal's deeds:
    /// "Still done: 2 commits, 1 push, 3 messages to other chats, 1 tab closed".
    static func stillDoneLine(tools: [TranscriptLog.Entry], deeds: [ArsenalDeed]) -> String? {
        var commits = 0
        var pushes = 0
        // Shell commands only (Claude's Bash, Codex's Run): a search or a read that mentions git isn't one.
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

    /// How many times a shell command runs `git … <verb>` (`git commit`, `cd x && git -C dir push`):
    /// each command in it (split at `;`, `&&`, `||`, `|`, a new line) that starts with `git`
    /// (after `VAR=value`s), its options skipped, whose subcommand is `verb`. Words that only
    /// mention it (`echo git commit`) don't count.
    static func gitRuns(_ verb: String, in command: String) -> Int {
        let commands = command.split(whereSeparator: { ";&|\n".contains($0) })
        var runs = 0
        for part in commands {
            var words = part.split(whereSeparator: { $0.isWhitespace || "()".contains($0) }).map(String.init)
            while let first = words.first, first.contains("="), !first.hasPrefix("-") { words.removeFirst() }
            guard let first = words.first, first == "git" || first.hasSuffix("/git") else { continue }
            var next = 1
            // Options before the subcommand; -C and -c take a value.
            while next < words.count, words[next].hasPrefix("-") {
                next += ["-C", "-c", "--git-dir", "--work-tree"].contains(words[next]) ? 2 : 1
            }
            if next < words.count, words[next] == verb { runs += 1 }
        }
        return runs
    }

    /// Kore's agent channel: a rollback of `chat` cut the turns `cut`; the tabs it opened in them
    /// stop reporting back and its asks from them end. The tabs still working come back (for Stop
    /// them · Keep).
    @MainActor package static var arsenalRolledBack: ((_ chat: Chat, _ cut: Set<String>) -> [Chat])?

    /// After a rollback to `entry` went through: what Kore saw its cut turns do, said; their tabs
    /// and asks let go.
    func afterRollback(cut: Set<String>, stillDone: String?) {
        guard !cut.isEmpty else { return }
        arsenalRolledBack(cut)
        if let stillDone { note(stillDone) }
        arsenalDeeds.removeAll { cut.contains($0.turn) }
        rolledBackHere?(cut)
        rollbackOrphans = Self.arsenalRolledBack?(self, cut) ?? []
    }

    /// The line over the composer after a rollback: "2 chats it opened are still working".
    package var rollbackOrphansLine: String? {
        let working = rollbackOrphans.filter { !$0.closed }
        guard !working.isEmpty else { return nil }
        return working.count == 1 ? "1 chat it opened is still working" : "\(working.count) chats it opened are still working"
    }

    /// Stop them: each one's turn stopped, as kore_stop stops it.
    package func stopRollbackOrphans() {
        for chat in rollbackOrphans where !chat.closed { chat.stop() }
        rollbackOrphans = []
    }

    /// Keep: they go on, unlinked.
    package func keepRollbackOrphans() { rollbackOrphans = [] }
}
