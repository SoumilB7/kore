import Foundation

public struct HandoffRecord: Codable, Sendable, Equatable {
    static let translatorVersion = 1

    public struct Side: Codable, Sendable, Equatable {
        public let cli: String
        public let session: String

        public init(cli: String, session: String) {
            self.cli = cli
            self.session = session
        }
    }

    public struct Carried: Codable, Sendable, Equatable {
        public var full: Int
        public var condensed: Int
        public var bare: Int
        public var notCarried: Int
        public var notCarriedKnown: Bool?
        public var notCarriedFrom: Date?
        public var notCarriedTo: Date?
        public var unknown: Int
        public var summary: Bool
        public var tokens: Int
        public var budget: Int

        public init(_ plan: HandoffPlan) {
            full = plan.count(.full)
            condensed = plan.count(.condensed)
            bare = plan.count(.bare)
            notCarried = plan.notCarried
            notCarriedKnown = plan.notCarriedKnown
            notCarriedFrom = plan.notCarriedFrom
            notCarriedTo = plan.notCarriedTo
            unknown = plan.unknown
            summary = plan.summary != nil
            tokens = plan.tokens
            budget = plan.budget
        }
    }

    public let source: Side
    public let sourceFile: String
    public let sourceProduct: String
    let cutoff: String?
    public let sourceTitle: String
    public let sourceModel: String?
    public let target: Side
    public let targetModel: String?
    public let folder: String
    public let at: Date
    public let carried: Carried
    public let translator: Int
    public let written: [String]
    public let instructions: String?

    public init(
        source: Side, sourceFile: URL, sourceProduct: String, cutoff: String?, sourceTitle: String, sourceModel: String?, target: Side, targetModel: String?,
        folder: URL, at: Date = Date(), carried: Carried, written: [String] = [], instructions: String? = nil
    ) {
        self.source = source
        self.sourceFile = sourceFile.path
        self.sourceProduct = sourceProduct
        self.cutoff = cutoff
        self.sourceTitle = sourceTitle
        self.sourceModel = sourceModel
        self.target = target
        self.targetModel = targetModel
        self.folder = folder.path
        self.at = at
        self.carried = carried
        translator = Self.translatorVersion
        self.written = written
        self.instructions = instructions
    }
}

public enum HandoffRecords {
    package static let root = HostSetting<URL?>(nil)

    static var directory: URL {
        if let root = root.value { return root }
        return KoreFolders.support.appendingPathComponent("handoffs")
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var listed: (directory: URL, names: Set<String>)?
    nonisolated(unsafe) private static var read: [String: HandoffRecord] = [:]

    public static func save(_ record: HandoffRecord, history: [HandoffTurn], summary: String? = nil) throws {
        let directory = directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        let shown = history.map { turn in
            var turn = turn
            turn.images = turn.images.compactMap { ImageFit.thumbnail($0) }
            turn.pdfs = nil
            for index in turn.steps.indices { turn.steps[index].images = [] }
            return turn
        }
        try ClaudeHandoffWriter.create(file(record.target.session, in: directory, suffix: ".history"), try encoder.encode(shown))
        if let summary { try ClaudeHandoffWriter.create(file(record.target.session, in: directory, suffix: ".summary", type: "txt"), Data(summary.utf8)) }
        encoder.outputFormatting.insert(.prettyPrinted)
        try ClaudeHandoffWriter.create(file(record.target.session, in: directory), try encoder.encode(record))
        lock.withLock {
            if listed?.directory == directory { listed?.names.insert(record.target.session) }
            read[record.target.session] = record
        }
    }

    public static func record(target session: String) -> HandoffRecord? {
        let directory = directory
        let known: Bool = lock.withLock {
            if listed?.directory != directory {
                let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
                listed = (directory, Set(names.filter { $0.hasSuffix(".json") && !$0.hasSuffix(".history.json") }.map { String($0.dropLast(5)) }))
                read = [:]
            }
            return listed?.names.contains(session) == true
        }
        guard known else { return nil }
        if let record = lock.withLock({ read[session] }) { return record }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: file(session, in: directory)),
            let record = try? decoder.decode(HandoffRecord.self, from: data)
        else { return nil }
        lock.withLock { read[session] = record }
        return record
    }

    public static func alias(_ record: HandoffRecord, session: String) {
        let directory = directory
        let from = record.target.session
        guard Self.record(target: session) == nil, let data = try? Data(contentsOf: file(from, in: directory)),
            var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
            var target = object["target"] as? [String: Any]
        else { return }
        target["session"] = session
        object["target"] = target
        guard let copy = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        else { return }
        for (suffix, type) in [(".history", "json"), (".summary", "txt")] {
            if let kept = try? Data(contentsOf: file(from, in: directory, suffix: suffix, type: type)) {
                try? ClaudeHandoffWriter.create(file(session, in: directory, suffix: suffix, type: type), kept)
            }
        }
        try? ClaudeHandoffWriter.create(file(session, in: directory), copy)
        lock.withLock { if listed?.directory == directory { listed?.names.insert(session) } }
    }

    static let untracked = "untracked-"

    public static func chained(_ segment: HandoffSegment) -> HandoffSegment {
        guard let record = record(target: segment.sessionId), let earlier = history(target: segment.sessionId) else { return segment }
        var segment = segment
        let written = Set(record.written)
        segment.turns.removeAll { written.contains($0.id) || ($0.id.hasPrefix(untracked) && record.target.cli == "codex") }
        segment.turns.insert(contentsOf: earlier, at: 0)
        return segment
    }

    public static func history(target session: String) -> [HandoffTurn]? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? Data(contentsOf: file(session, in: directory, suffix: ".history"))).flatMap {
            try? decoder.decode([HandoffTurn].self, from: $0)
        }
    }

    public static func forget(target session: String) {
        let directory = directory
        for url in [file(session, in: directory), file(session, in: directory, suffix: ".history"), file(session, in: directory, suffix: ".summary", type: "txt")] {
            try? FileManager.default.removeItem(at: url)
        }
        lock.withLock {
            if listed?.directory == directory { listed?.names.remove(session) }
            read[session] = nil
        }
    }

    public static func summary(target session: String) -> String? {
        (try? Data(contentsOf: file(session, in: directory, suffix: ".summary", type: "txt"))).map { String(decoding: $0, as: UTF8.self) }
    }

    private static func file(_ session: String, in directory: URL, suffix: String = "", type: String = "json") -> URL {
        let name = String(session.map { $0.isLetter || $0.isNumber || $0 == "-" ? $0 : "_" })
        return directory.appendingPathComponent("\(name)\(suffix).\(type)")
    }
}
