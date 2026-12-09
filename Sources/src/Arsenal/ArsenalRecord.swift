import Foundation
import KoreCore

/// Kore's own record of one chat's Arsenal messages (never in a CLI's files): each message's
/// sender by the ids it goes by (Kore's, and its CLI's once known), the chat its work reports to
/// (by that chat's key), the reports waiting for this chat's agent, and those it was given in a
/// tool's result, each at the point it was given. A chat reopened from History, or after a
/// relaunch, shows the same tags and chips, and a report still reaches its sender.
package struct ArsenalRecord: Codable, Equatable, Sendable {
    package struct Message: Codable, Equatable, Sendable {
        /// Kore's id for it, then its CLI's where that differs (a Codex turn's, an id read back).
        package var ids: [String]
        package var sender: MessageSender
        /// Its text's fingerprint (`fingerprint`): one read back under an id Kore never saw is
        /// found by it, the record keeping no text of its own.
        package var text: String?
        /// Its CLI's id is known (`alias`): no other message read back binds to it by text.
        package var bound = false
        /// Shown under one of its ids in this run: no message that comes live binds to it by text
        /// (the owner typing the same words). Not kept.
        package var live = false

        enum CodingKeys: String, CodingKey { case ids, sender, text, bound }

        init(ids: [String], sender: MessageSender, text: String?, bound: Bool = false) {
            (self.ids, self.sender, self.text, self.bound) = (ids, sender, text, bound)
        }

        package init(from decoder: any Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            ids = try c.decode([String].self, forKey: .ids)
            sender = try c.decode(MessageSender.self, forKey: .sender)
            text = try c.decodeIfPresent(String.self, forKey: .text)
            bound = try c.decodeIfPresent(Bool.self, forKey: .bound) ?? false
        }
    }

    /// A report given to this chat's agent with a tool's result: a chip where it was given,
    /// after `anchor` (the CLI id of the last message before it; nil: before any).
    package struct Chip: Codable, Equatable, Sendable {
        package var report: MessageSender
        package var anchor: String?
        /// The turn it was given in (Codex's ids hold across a relaunch where Kore's don't).
        package var turn: String?
        package var at: Date
    }

    package var version = 2
    /// Oldest first, at most `limit`.
    package var messages: [Message] = []
    /// The key of the chat told once this chat's work on its message ends (`Chat.arsenalReportTo`).
    package var reportTo: String?
    /// Reports for this chat not yet given to its agent, oldest first.
    package var pending: [MessageSender] = []
    /// Reports given with a tool's result, oldest first, at most `limit`.
    package var chips: [Chip] = []
    /// Carried from another session (a copy, a move): its ids are that session's until this
    /// one's history is read in (`remapped`).
    package var carried: String?
    /// Messages Kore holds for this chat until its work has ended (`Chat.queueSend`), in order.
    package var queue: [HeldSend] = []
    /// The ids of held messages taken from a Mac's own queue for this chat (F18, M5), at most
    /// `limit`: the same one drained again is taken no more, held still or sent.
    package var drained: [String] = []

    /// The most messages (and chips) kept: the oldest go first.
    package static let limit = 500

    /// How far apart a message read back and the one Kore sent may be for a text match.
    static let textWindow: TimeInterval = 600

    package init() {}

    /// What an older record lacks is empty.
    package init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        messages = try c.decodeIfPresent([Message].self, forKey: .messages) ?? []
        reportTo = try c.decodeIfPresent(String.self, forKey: .reportTo)
        pending = try c.decodeIfPresent([MessageSender].self, forKey: .pending) ?? []
        chips = try c.decodeIfPresent([Chip].self, forKey: .chips) ?? []
        carried = try c.decodeIfPresent(String.self, forKey: .carried)
        queue = try c.decodeIfPresent([HeldSend].self, forKey: .queue) ?? []
        drained = try c.decodeIfPresent([String].self, forKey: .drained) ?? []
    }

    package var isEmpty: Bool { messages.isEmpty && reportTo == nil && pending.isEmpty && chips.isEmpty && queue.isEmpty && drained.isEmpty }

    /// Holds or held `id` already: in its queue, drained before, or a message it bound.
    package func holds(_ id: String) -> Bool { drained.contains(id) || queue.contains { $0.id == id } || sender(for: id) != nil }

    /// A message a Mac held for this chat, drained into its queue once (by its id), in its place
    /// by when it was sent among the messages held here. False: it had it already.
    package mutating func takeDrained(_ item: HeldSend) -> Bool {
        guard !holds(item.id) else { return false }
        queue.insert(item, at: queue.firstIndex { $0.at > item.at } ?? queue.endIndex)
        drained.append(item.id)
        if drained.count > Self.limit { drained.removeFirst(drained.count - Self.limit) }
        return true
    }

    package func sender(for id: String) -> MessageSender? {
        messages.last { $0.ids.contains(id) }?.sender
    }

    /// The message a text read back is, by its fingerprint: of those not bound yet, the earliest
    /// sent within `textWindow` of `at` (any time when `at` is nil); none in the window, none.
    package func unbound(text: String, at: Date?) -> Int? {
        let mark = Self.fingerprint(text)
        return messages.indices.filter { i in
            let m = messages[i]
            guard !m.bound, m.text == mark, at == nil || !m.live else { return false }
            return at.map { abs($0.timeIntervalSince(m.sender.at)) <= Self.textWindow } ?? true
        }.min { messages[$0].sender.at < messages[$1].sender.at }
    }

    /// The sender of a message read back as `id` with `text`: by its id, else by its text
    /// (`unbound`), which binds it to `id` from then on. `changed`: the record took `id`.
    package mutating func bind(id: String?, text: String, at: Date?) -> (sender: MessageSender?, changed: Bool) {
        if let id, let i = messages.lastIndex(where: { $0.ids.contains(id) }) {
            if at != nil { messages[i].live = true }
            return (messages[i].sender, false)
        }
        guard let i = unbound(text: text, at: at) else { return (nil, false) }
        if let id { messages[i].ids.append(id) }
        messages[i].bound = true
        return (messages[i].sender, true)
    }

    /// A short stable fingerprint of a message's text (64-bit FNV-1a, hex).
    package static func fingerprint(_ text: String) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash = hash &* 0x100_0000_01b3
        }
        return String(hash, radix: 16)
    }

    package mutating func add(_ sender: MessageSender, id: String, text: String? = nil) {
        messages.removeAll { $0.ids.contains(id) }
        messages.append(Message(ids: [id], sender: sender, text: text.map(Self.fingerprint)))
        if messages.count > Self.limit { messages.removeFirst(messages.count - Self.limit) }
    }

    /// `alias` names the same message as `id` (its CLI's id, once known). False when `id` isn't
    /// one of its messages, or already has it.
    @discardableResult
    package mutating func alias(_ alias: String, for id: String) -> Bool {
        guard alias != id, let i = messages.lastIndex(where: { $0.ids.contains(id) }), !messages[i].ids.contains(alias) else { return false }
        messages[i].ids.append(alias)
        messages[i].bound = true
        return true
    }

    /// A report given with a tool's result, after `anchor`.
    package mutating func delivered(_ reports: [MessageSender], anchor: String?, turn: String? = nil, at: Date = Date()) {
        chips += reports.map { Chip(report: $0, anchor: anchor, turn: turn, at: at) }
        if chips.count > Self.limit { chips.removeFirst(chips.count - Self.limit) }
    }

    /// The messages of `ids` gone (a rollback cut them), with the chips given after them.
    package mutating func drop(_ ids: Set<String>) {
        messages.removeAll { !ids.isDisjoint(with: $0.ids) }
        chips.removeAll { $0.anchor.map(ids.contains) == true }
    }

    /// Only what the chat's whole history still has (`ids`, every message's): messages none of
    /// whose ids it holds, and chips after a message it no longer holds, go.
    package mutating func prune(keeping ids: Set<String>) {
        messages.removeAll { ids.isDisjoint(with: $0.ids) }
        chips.removeAll { chip in chip.anchor.map { !ids.contains($0) } == true && chip.turn.map { !ids.contains($0) } != false }
    }

    /// What a history read in so far (`ids`, its last pages) no longer has: it's the
    /// conversation's end, so only messages after the oldest one it holds can be gone (those
    /// before may be in pages not read yet), with the chips given after them.
    package mutating func prune(tail ids: Set<String>) {
        guard let first = messages.firstIndex(where: { !ids.isDisjoint(with: $0.ids) }) else { return }
        let gone = Set(messages[(first + 1)...].filter { ids.isDisjoint(with: $0.ids) }.flatMap(\.ids))
        guard !gone.isEmpty else { return }
        messages.removeAll { !gone.isDisjoint(with: $0.ids) }
        chips.removeAll { $0.anchor.map(gone.contains) == true }
    }

    /// This record as another session's (a fork's, a copy's, a move's): its messages in order,
    /// matched by text to `fresh` (the new session's, in order, by its ids), each under its
    /// new id; chips after a message follow it. What has no match is left out; nothing pending.
    package func remapped(onto fresh: [(id: String, text: String)]) -> ArsenalRecord {
        var out = ArsenalRecord()
        var map: [String: String] = [:]
        var from = 0
        let marks = fresh.map { Self.fingerprint($0.text) }
        for message in messages {
            guard let mark = message.text, let i = marks[from...].firstIndex(of: mark) else { continue }
            out.messages.append(Message(ids: [fresh[i].id], sender: message.sender, text: mark, bound: true))
            for id in message.ids { map[id] = fresh[i].id }
            from = i + 1
        }
        out.chips = chips.compactMap { chip in
            guard let anchor = chip.anchor else { return chip }
            return map[anchor].map { Chip(report: chip.report, anchor: $0, turn: nil, at: chip.at) }
        }
        return out
    }

    /// `other`'s, with this one's on top (newer): a record read from disk taking in what this
    /// run kept before it knew the chat's key.
    package func merged(over other: ArsenalRecord) -> ArsenalRecord {
        var out = other
        for message in messages {
            out.messages.removeAll { !Set($0.ids).isDisjoint(with: message.ids) }
            out.messages.append(message)
        }
        if out.messages.count > Self.limit { out.messages.removeFirst(out.messages.count - Self.limit) }
        if reportTo != nil { out.reportTo = reportTo }
        out.pending += pending.filter { !out.pending.contains($0) }
        out.chips += chips.filter { !out.chips.contains($0) }
        out.queue += queue.filter { mine in !out.queue.contains { $0.id == mine.id } }
        out.drained += drained.filter { !out.drained.contains($0) }
        if out.drained.count > Self.limit { out.drained.removeFirst(out.drained.count - Self.limit) }
        return out
    }
}

/// The records, one small JSON file per chat in Kore's Application Support
/// (`Kore/arsenal-messages/<key>.json`, 0600): by the chat's CLI session id, or a box chat's id
/// on the Mac. Written in one step after each change; read once a chat knows its key.
package enum ArsenalRecords {
    /// Where they go instead: a test's or a storyline run's folder. Nil in Kore.
    package static let root = HostSetting<URL?>(nil)

    /// Whether Kore keeps them at all (KoreUI's `Workspace.persists`: nothing from dev runs). Off
    /// until the app says so, and always in tests and kore-host; `root` set keeps them there.
    @MainActor package static var persists: () -> Bool = { false }

    @MainActor static var directory: URL? {
        if let root = root.value { return root }
        return persists() && !KoreLog.keepsNothing ? KoreFolders.support.appendingPathComponent("arsenal-messages", isDirectory: true) : nil
    }

    /// A key as a file name: ASCII letters, digits, `-`, `_` and `.` kept, anything else `_`.
    package static func fileName(_ key: String) -> String {
        let safe = String(key.unicodeScalars.map { ($0.isASCII && CharacterSet.alphanumerics.contains($0)) || "-_.".unicodeScalars.contains($0) ? Character($0) : "_" })
        return (safe.hasPrefix(".") ? "_" + safe.dropFirst() : safe) + ".json"
    }

    @MainActor package static func url(_ key: String) -> URL? { directory?.appendingPathComponent(fileName(key)) }

    @MainActor package static func read(_ key: String) -> ArsenalRecord? {
        guard let url = url(key), let data = try? Data(contentsOf: url) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .deferredToDate
        return try? decoder.decode(ArsenalRecord.self, from: data)
    }

    /// Writes it (0600, in one step), or removes the file when there's nothing in it.
    @MainActor package static func write(_ record: ArsenalRecord, key: String) {
        guard let url = url(key) else { return }
        if record.isEmpty {
            try? FileManager.default.removeItem(at: url)
            return
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        // Exactly as kept (a record read back equals the one written).
        encoder.dateEncodingStrategy = .deferredToDate
        guard let data = try? encoder.encode(record) else { return }
        try? SecretFile.write(data, to: url)
    }

    /// The chat is gone for good (Kore deleted or forgot it): its record too.
    @MainActor package static func remove(_ key: String) {
        guard let url = url(key) else { return }
        try? FileManager.default.removeItem(at: url)
    }
}
