import Foundation
import KoreCore
import LinkProtocol
import src

package final class MacUsageLedger: @unchecked Sendable {
    package static let shared = MacUsageLedger(url: KoreFolders.support.appendingPathComponent("usage/peer-ledger.jsonl"))

    package let url: URL
    private let queue = DispatchQueue(label: "kore.mac-usage-ledger", qos: .utility)

    package var now: @Sendable () -> Date {
        get { queue.sync { _now } }
        set { queue.async { self._now = newValue } }
    }
    package var known: @Sendable () -> KoreSessions.Known {
        get { queue.sync { _known } }
        set {
            queue.async {
                self._known = newValue
                self.knownCache = nil
            }
        }
    }

    package static let keep: TimeInterval = 7 * 86400
    package static let pageMax = 500
    static let ownSources: Set<String> = ["stream", "read"]

    private var _now: @Sendable () -> Date = { Date() }
    private var _known: @Sendable () -> KoreSessions.Known = { KoreSessions.shared.known() }
    private var lines: [UsageLine] = []
    private var loaded = false
    private var ids: Set<String> = []
    private var knownCache: (at: Date, value: KoreSessions.Known)?
    private var _lastPageSteps = 0

    var lastPageSteps: Int { queue.sync { _lastPageSteps } }

    package init(url: URL) {
        self.url = url
    }

    package func request(session: String, provider: String, _ usage: RequestUsage) {
        guard !usage.id.isEmpty, !session.isEmpty else { return }
        queue.async { self.take(session: session, provider: provider, usage) }
    }

    package func plan(_ snapshot: PlanSnapshot) {
        guard Self.ownSources.contains(snapshot.source), let account = snapshot.account, !account.isEmpty, !account.hasPrefix("plan:"),
            !snapshot.windows.isEmpty
        else { return }
        queue.async {
            self.load()
            let readings = snapshot.windows.map {
                PlanWindowWire(minutes: $0.minutes, used: $0.used, resets: $0.resetsAt.map(Self.ms), limit: $0.limit)
            }
            let chat = snapshot.cli == "claude" ? snapshot.chat : nil
            self.add(UsageLine.plan(n: self.nextNumber(), at: Self.ms(snapshot.at), provider: snapshot.cli, acct: account, readings: readings, chat: chat))
        }
    }

    private func take(session: String, provider: String, _ usage: RequestUsage) {
        load()
        guard !ids.contains(Self.key(provider, usage.id)) else { return }
        let account = usage.account ?? knownAccount(provider, session, at: usage.at)
        guard let account, !account.isEmpty, !account.hasPrefix("plan:") else { return }
        add(
            UsageLine(
                n: nextNumber(), at: Self.ms(usage.at), chat: session, provider: provider, id: usage.id, model: usage.model, agent: usage.agent,
                input: usage.input, output: usage.output, cacheRead: usage.cacheRead, cacheWrite5m: usage.cacheWrite5m,
                cacheWrite1h: usage.cacheWrite1h, acct: account))
    }

    package func since(_ cursor: Int?, id: String, plan: Bool) async -> UsageWire.Page {
        await withCheckedContinuation { done in
            queue.async { done.resume(returning: self.page(after: cursor, id: id, plan: plan)) }
        }
    }

    private func page(after cursor: Int?, id: String, plan: Bool) -> UsageWire.Page {
        load()
        let time = _now()
        let from = cursor ?? 0
        var low = 0
        var high = lines.count
        var steps = 0
        defer { _lastPageSteps = steps }
        while low < high {
            steps += 1
            let mid = (low + high) / 2
            if lines[mid].n > from { high = mid } else { low = mid + 1 }
        }
        var page: [UsageLine] = []
        var more = false
        var last: Int?
        var index = low
        while index < lines.endIndex {
            let line = lines[index]
            index += 1
            steps += 1
            guard !old(line, at: time) else { continue }
            guard plan || !line.isPlan else {
                last = line.n
                continue
            }
            if page.count == Self.pageMax {
                more = true
                break
            }
            page.append(line)
            last = line.n
        }
        let end = more ? page.last?.n : last
        return UsageWire.Page(id: id, lines: page, cursor: end ?? from, more: more)
    }

    package func settle() async {
        await withCheckedContinuation { done in queue.async { done.resume() } }
    }

    private static func key(_ provider: String, _ id: String) -> String { provider + "|" + id }
    private static func ms(_ date: Date) -> Int64 { Int64((date.timeIntervalSince1970 * 1000).rounded()) }

    private func knownAccount(_ provider: String, _ session: String, at time: Date) -> String? {
        if let cache = knownCache, let found = cache.value.account(provider, session, at: time) { return found }
        let at = Date()
        if let cache = knownCache, at.timeIntervalSince(cache.at) < 1 { return nil }
        let value = _known()
        knownCache = (at, value)
        return value.account(provider, session, at: time)
    }

    private func old(_ line: UsageLine, at time: Date) -> Bool { Double(Self.ms(time) - line.at) > Self.keep * 1000 }

    private func nextNumber() -> Int { (lines.last?.n ?? 0) + 1 }

    private func load() {
        guard !loaded else { return }
        loaded = true
        let decoder = JSONDecoder()
        var read = (try? Data(contentsOf: url)).map { data in
            data.split(separator: 0x0A).compactMap { try? decoder.decode(UsageLine.self, from: Data($0)) }
        } ?? []
        if zip(read, read.dropFirst()).contains(where: { $0.n >= $1.n }) { read.sort { $0.n < $1.n } }
        lines = read
        ids = Set(read.lazy.filter { !$0.isPlan }.map { Self.key($0.provider, $0.id) })
    }

    private func add(_ line: UsageLine) {
        lines.append(line)
        if !line.isPlan { ids.insert(Self.key(line.provider, line.id)) }
        let time = _now()
        if let first = lines.first, Double(Self.ms(time) - first.at) > (Self.keep + 86400) * 1000 {
            lines.removeAll { old($0, at: time) }
            ids = Set(lines.lazy.filter { !$0.isPlan }.map { Self.key($0.provider, $0.id) })
            return rewrite(lines)
        }
        guard var data = try? Self.encoder.encode(line) else { return }
        data.append(0x0A)
        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if !FileManager.default.fileExists(atPath: url.path) {
                FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
            }
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
        } catch {}
    }

    private func rewrite(_ all: [UsageLine]) {
        var data = Data()
        for line in all {
            guard let one = try? Self.encoder.encode(line) else { continue }
            data.append(one)
            data.append(0x0A)
        }
        try? LoginVault.writePrivate(data, to: url)
    }

    private static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return e
    }()
}
