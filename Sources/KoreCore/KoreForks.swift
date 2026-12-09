import Foundation

public final class KoreForks: @unchecked Sendable {
    public struct Fork: Sendable, Equatable, Codable {
        public var cli: String
        public var folder: String
        public var key: String
        public var id: String
        public var title: String
        public var from: String
        public var at: String
        public var source: String?
        public var t: Double
        public var made: Bool

        public init(
            cli: String, folder: URL, key: String, title: String, from: String, at: String, source: String?,
            at time: Date = Date()
        ) {
            self.cli = cli
            self.folder = folder.standardizedFileURL.path
            self.key = key
            id = key
            self.title = title
            self.from = from
            self.at = at
            self.source = source
            t = time.timeIntervalSince1970.rounded()
            made = false
        }

        func matches(_ cli: String, _ id: String) -> Bool { self.cli == cli && (self.id == id || key == id) }
    }

    public let url: URL?
    private let queue = DispatchQueue(label: "Kore.forks", qos: .utility)
    private var loaded: [Fork]?

    public init(url: URL?) { self.url = url }

    public static let shared = KoreForks(url: UsagePaths.current.support?.appendingPathComponent("forks.json"))

    public func add(_ fork: Fork) {
        change { forks in
            forks.removeAll { $0.cli == fork.cli && $0.key == fork.key }
            forks.append(fork)
            return true
        }
    }

    public func identified(cli: String, key: String, as id: String) {
        change { forks in
            guard let i = forks.firstIndex(where: { $0.cli == cli && $0.key == key }), forks[i].id != id else { return false }
            forks[i].id = id
            forks[i].made = true
            return true
        }
    }

    public func sent(cli: String, key: String) {
        change { forks in
            guard let i = forks.firstIndex(where: { $0.cli == cli && $0.key == key }), !forks[i].made else { return false }
            forks[i].made = true
            return true
        }
    }

    public func rename(cli: String, id: String, to title: String) {
        change { forks in
            guard let i = forks.firstIndex(where: { $0.matches(cli, id) }), forks[i].title != title else { return false }
            forks[i].title = title
            return true
        }
    }

    public func forget(cli: String, id: String) {
        change { forks in
            let before = forks.count
            forks.removeAll { $0.matches(cli, id) }
            return forks.count != before
        }
    }

    public func find(cli: String, id: String) -> Fork? {
        queue.sync { load().last { $0.matches(cli, id) } }
    }

    public func forks(cli: String, folder: URL) -> [Fork] {
        let path = folder.standardizedFileURL.path
        return queue.sync { load().filter { $0.cli == cli && $0.folder == path } }
    }

    public func merged(_ listed: [SessionSummary], cli: String, agent: SessionSummary.Agent, folder: URL) -> [SessionSummary] {
        let forks = forks(cli: cli, folder: folder)
        guard !forks.isEmpty else { return listed }
        let (sessions, settled, made) = Self.merge(listed, forks: forks, agent: agent)
        if !settled.isEmpty || !made.isEmpty {
            change { all in
                all.removeAll { $0.cli == cli && settled.contains($0.key) }
                for i in all.indices where all[i].cli == cli && made.contains(all[i].key) { all[i].made = true }
                return true
            }
        }
        return sessions
    }

    public static func merge(_ listed: [SessionSummary], forks: [Fork], agent: SessionSummary.Agent)
        -> (sessions: [SessionSummary], settled: Set<String>, made: Set<String>)
    {
        var sessions = listed
        var settled: Set<String> = []
        var made: Set<String> = []
        for fork in forks {
            if let i = sessions.firstIndex(where: { $0.id == fork.id }) {
                let own = sessions[i]
                if own.title == fork.title {
                    settled.insert(fork.key)
                } else {
                    sessions[i] = SessionSummary(
                        id: own.id, agent: own.agent, title: fork.title, updated: own.updated, archived: own.archived, file: own.file)
                    if !fork.made { made.insert(fork.key) }
                }
            } else {
                sessions.append(SessionSummary(id: fork.id, agent: agent, title: fork.title, updated: Date(timeIntervalSince1970: fork.t)))
            }
        }
        return (sessions, settled, made)
    }

    public func sync() { queue.sync {} }

    private func change(_ edit: @escaping @Sendable (inout [Fork]) -> Bool) {
        queue.async { [self] in
            var forks = load()
            guard edit(&forks) else { return }
            let cutoff = Date().addingTimeInterval(-Self.keep).timeIntervalSince1970
            forks.removeAll { $0.t < cutoff }
            loaded = forks
            save(forks)
        }
    }

    static let keep: TimeInterval = 90 * 24 * 3600

    private func load() -> [Fork] {
        if let loaded { return loaded }
        let forks = url.flatMap { try? Data(contentsOf: $0) }.flatMap { try? JSONDecoder().decode([Fork].self, from: $0) } ?? []
        loaded = forks
        return forks
    }

    private func save(_ forks: [Fork]) {
        guard let url else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes, .sortedKeys]
        guard let data = try? encoder.encode(forks) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}
