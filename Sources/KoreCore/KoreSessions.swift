import Foundation

public final class KoreSessions: @unchecked Sendable {
    public struct Line: Sendable, Equatable, Codable {
        public var t: Double
        public var cli: String
        public var id: String
        public var folder: String?
        public var launch: String?
        public var acct: String?
    }

    public struct Known: Sendable, Equatable {
        public var since: Date?
        public var ids: [String: Set<String>]
        public var accounts: [String: [(since: Date, acct: String)]]

        public init(since: Date?, ids: [String: Set<String>], accounts: [String: [(since: Date, acct: String)]] = [:]) {
            self.since = since
            self.ids = ids
            self.accounts = accounts
        }

        public func account(_ cli: String, _ id: String, at time: Date) -> String? {
            accounts[cli + "/" + id]?.last { $0.since <= time.addingTimeInterval(60) }?.acct
        }

        public static func == (a: Self, b: Self) -> Bool {
            a.since == b.since && a.ids == b.ids
                && a.accounts.mapValues { $0.map(\.acct) } == b.accounts.mapValues { $0.map(\.acct) }
                && a.accounts.mapValues { $0.map(\.since) } == b.accounts.mapValues { $0.map(\.since) }
        }

        public static let none = Known(since: nil, ids: [:])

        public func contains(_ cli: String, _ id: String) -> Bool { ids[cli]?.contains(id) == true }
    }

    public let url: URL?
    private let logs: URL?
    private let queue = DispatchQueue(label: "Kore.usage.sessions", qos: .utility)
    private var loaded: [Line]?

    public init(url: URL?, logs: URL? = nil) {
        self.url = url
        self.logs = logs
    }

    public static let shared = KoreSessions(
        url: UsagePaths.current.support?.appendingPathComponent("sessions.jsonl"), logs: UsagePaths.current.logs)

    public func record(cli: String, session: String?, folder: URL?, launch: String, account: String? = nil, at: Date = Date()) {
        guard url != nil, let session, !session.isEmpty, session != "-" else { return }
        let line = Line(t: at.timeIntervalSince1970.rounded(), cli: cli, id: session, folder: folder?.path, launch: launch, acct: account)
        queue.async { [self] in
            var lines = load()
            let before = lines.filter { $0.cli == cli && $0.id == session }
            if !before.isEmpty {
                guard let account, account != before.last(where: { $0.acct != nil })?.acct else { return }
            }
            lines.append(line)
            loaded = lines
            append([line])
        }
    }

    public func sync() { queue.sync {} }

    public func ids(cli: String, folder: URL) -> [String] {
        queue.sync {
            var seen = Set<String>()
            return load().reversed().filter { $0.cli == cli && $0.folder == folder.path && seen.insert($0.id).inserted }.map(\.id)
        }
    }

    public func known() -> Known {
        queue.sync {
            let lines = load()
            var ids: [String: Set<String>] = [:]
            var accounts: [String: [(since: Date, acct: String)]] = [:]
            for line in lines {
                ids[line.cli, default: []].insert(line.id)
                if let acct = line.acct { accounts[line.cli + "/" + line.id, default: []].append((Date(timeIntervalSince1970: line.t), acct)) }
            }
            return Known(since: lines.map(\.t).min().map(Date.init(timeIntervalSince1970:)), ids: ids, accounts: accounts)
        }
    }

    private func load() -> [Line] {
        if let loaded { return loaded }
        guard let url else { return [] }
        let lines: [Line]
        if let data = try? Data(contentsOf: url) {
            let decoder = JSONDecoder()
            lines = data.split(separator: 0x0A).compactMap { try? decoder.decode(Line.self, from: Data($0)) }
        } else {
            lines = logs.map(Self.fromLog) ?? []
            append(lines)
        }
        loaded = lines
        return lines
    }

    private func append(_ lines: [Line]) {
        guard let url, !lines.isEmpty else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
        var data = Data()
        for line in lines {
            guard let json = try? encoder.encode(line) else { continue }
            data.append(json)
            data.append(0x0A)
        }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(url.path, O_WRONLY | O_APPEND | O_CREAT, 0o644)
        guard fd >= 0 else { return }
        defer { close(fd) }
        _ = data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
    }

    static func fromLog(_ folder: URL) -> [Line] {
        let stamp = ISO8601DateFormatter()
        stamp.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var seen: Set<String> = []
        var lines: [Line] = []
        for name in ["sessions.log.1", "sessions.log"] {
            guard let text = try? String(contentsOf: folder.appendingPathComponent(name), encoding: .utf8) else { continue }
            for row in text.split(separator: "\n") {
                guard let (time, body) = KoreLog.split(row), body.hasPrefix("started "), let at = stamp.date(from: String(time)) else { continue }
                var fields: [Substring: Substring] = [:]
                for pair in body.split(separator: " ") {
                    guard let equals = pair.firstIndex(of: "=") else { continue }
                    fields[pair[..<equals]] = pair[pair.index(after: equals)...]
                }
                guard let cli = fields["cli"], let chat = fields["chat"], chat != "-", seen.insert("\(cli) \(chat)").inserted else { continue }
                lines.append(Line(t: at.timeIntervalSince1970.rounded(), cli: String(cli), id: String(chat), folder: nil, launch: "log"))
            }
        }
        return lines.sorted { $0.t < $1.t }
    }
}
