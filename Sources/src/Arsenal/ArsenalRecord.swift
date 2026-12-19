import Foundation
import KoreCore

package struct ArsenalRecord: Codable, Equatable, Sendable {
    package struct Message: Codable, Equatable, Sendable {
        package var ids: [String]
        package var sender: MessageSender
        package var text: String?
        package var bound = false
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

    package struct Chip: Codable, Equatable, Sendable {
        package var report: MessageSender
        package var anchor: String?
        package var turn: String?
        package var at: Date
    }

    package var version = 2
    package var messages: [Message] = []
    package var reportTo: String?
    package var pending: [MessageSender] = []
    package var chips: [Chip] = []
    package var carried: String?
    package var queue: [HeldSend] = []
    package var drained: [String] = []
    var sending: [HeldSend] = []

    package static let limit = 500

    static let textWindow: TimeInterval = 600

    package init() {}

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
        sending = try c.decodeIfPresent([HeldSend].self, forKey: .sending) ?? []
    }

    package var isEmpty: Bool { messages.isEmpty && reportTo == nil && pending.isEmpty && chips.isEmpty && queue.isEmpty && drained.isEmpty && sending.isEmpty }

    package func holds(_ id: String) -> Bool { drained.contains(id) || queue.contains { $0.id == id } || sender(for: id) != nil }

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

    package func unbound(text: String, at: Date?) -> Int? {
        let mark = Self.fingerprint(text)
        return messages.indices.filter { i in
            let m = messages[i]
            guard !m.bound, m.text == mark, at == nil || !m.live else { return false }
            return at.map { abs($0.timeIntervalSince(m.sender.at)) <= Self.textWindow } ?? true
        }.min { messages[$0].sender.at < messages[$1].sender.at }
    }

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

    @discardableResult
    package mutating func alias(_ alias: String, for id: String) -> Bool {
        guard alias != id, let i = messages.lastIndex(where: { $0.ids.contains(id) }), !messages[i].ids.contains(alias) else { return false }
        messages[i].ids.append(alias)
        messages[i].bound = true
        return true
    }

    package mutating func delivered(_ reports: [MessageSender], anchor: String?, turn: String? = nil, at: Date = Date()) {
        chips += reports.map { Chip(report: $0, anchor: anchor, turn: turn, at: at) }
        if chips.count > Self.limit { chips.removeFirst(chips.count - Self.limit) }
    }

    package mutating func drop(_ ids: Set<String>) {
        messages.removeAll { !ids.isDisjoint(with: $0.ids) }
        chips.removeAll { $0.anchor.map(ids.contains) == true }
    }

    package mutating func prune(keeping ids: Set<String>) {
        messages.removeAll { ids.isDisjoint(with: $0.ids) }
        chips.removeAll { chip in chip.anchor.map { !ids.contains($0) } == true && chip.turn.map { !ids.contains($0) } != false }
    }

    package mutating func prune(tail ids: Set<String>) {
        guard let first = messages.firstIndex(where: { !ids.isDisjoint(with: $0.ids) }) else { return }
        let gone = Set(messages[(first + 1)...].filter { ids.isDisjoint(with: $0.ids) }.flatMap(\.ids))
        guard !gone.isEmpty else { return }
        messages.removeAll { !gone.isDisjoint(with: $0.ids) }
        chips.removeAll { $0.anchor.map(gone.contains) == true }
    }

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
        out.sending += sending.filter { mine in !out.sending.contains { $0.id == mine.id } }
        if out.drained.count > Self.limit { out.drained.removeFirst(out.drained.count - Self.limit) }
        return out
    }
}

package enum ArsenalRecords {
    package static let root = HostSetting<URL?>(nil)

    @MainActor package static var persists: () -> Bool = { false }

    @MainActor static var directory: URL? {
        if let root = root.value { return root }
        return persists() && !KoreLog.keepsNothing ? KoreFolders.support.appendingPathComponent("arsenal-messages", isDirectory: true) : nil
    }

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

    @MainActor package static func write(_ record: ArsenalRecord, key: String) {
        guard let url = url(key) else { return }
        if record.isEmpty {
            try? FileManager.default.removeItem(at: url)
            return
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .deferredToDate
        guard let data = try? encoder.encode(record) else { return }
        try? SecretFile.write(data, to: url)
    }

    @MainActor package static func remove(_ key: String) {
        guard let url = url(key) else { return }
        try? FileManager.default.removeItem(at: url)
    }
}
