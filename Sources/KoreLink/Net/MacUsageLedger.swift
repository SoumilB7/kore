import Foundation
import KoreCore
import LinkProtocol
import src

/// This Mac's own Kore usage, for the owner's other Macs (`usage.since` over `MacPeerLink`), as a
/// box keeps its own (`UsageLedger`): a line per model request this Mac's Kore chats made, with
/// the login it ran on, and a line per plan reading this Mac heard or read itself. A week of
/// them, numbered, in `usage/peer-ledger.jsonl` (0600). What came from another device (a box's,
/// another Mac's) is never kept here, so nothing goes round. A request whose login isn't known is
/// left out: on another Mac it can't be put to any login, and a wrong one would misstate it.
///
/// None of it runs on main: the lines live on a serial queue of their own. A request or a reading
/// is queued and returns at once; `since` is answered there. Each is bounded: an append adds one
/// line in place (no copy of the week), a page finds its cursor by binary search and reads at most
/// a page, the file is read once, and the week is trimmed at most once a day.
package final class MacUsageLedger: @unchecked Sendable {
    package static let shared = MacUsageLedger(url: KoreFolders.support.appendingPathComponent("usage/peer-ledger.jsonl"))

    package let url: URL
    private let queue = DispatchQueue(label: "kore.mac-usage-ledger", qos: .utility)

    /// The clock; set in the queue's order, so a line queued before it uses the one before.
    package var now: @Sendable () -> Date {
        get { queue.sync { _now } }
        set { queue.async { self._now = newValue } }
    }
    /// Each Kore chat's login over time (`KoreSessions`): the login of a request that didn't name
    /// one (Codex's reports don't).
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
    /// The sources of this Mac's own readings: a turn's report, a read Kore made.
    package static let ownSources: Set<String> = ["stream", "read"]

    // On `queue` only.
    private var _now: @Sendable () -> Date = { Date() }
    private var _known: @Sendable () -> KoreSessions.Known = { KoreSessions.shared.known() }
    /// In number order (each line one past the last).
    private var lines: [UsageLine] = []
    private var loaded = false
    private var ids: Set<String> = []
    private var knownCache: (at: Date, value: KoreSessions.Known)?
    private var _lastPageSteps = 0

    /// What the last page looked at: its search's steps and the lines it walked. A page is found,
    /// not walked to (tests count it, as a loaded Mac's clock can't say).
    package var lastPageSteps: Int { queue.sync { _lastPageSteps } }

    package init(url: URL) {
        self.url = url
    }

    // MARK: In

    /// A request one of this Mac's Kore chats made (`session`: its CLI session or thread).
    package func request(session: String, provider: String, _ usage: RequestUsage) {
        guard !usage.id.isEmpty, !session.isEmpty else { return }
        queue.async { self.take(session: session, provider: provider, usage) }
    }

    /// A plan reading this Mac heard or made: kept when it names its login and is this Mac's own.
    package func plan(_ snapshot: PlanSnapshot) {
        guard Self.ownSources.contains(snapshot.source), let account = snapshot.account, !account.isEmpty, !account.hasPrefix("plan:"),
            !snapshot.windows.isEmpty
        else { return }
        queue.async {
            self.load()
            let readings = snapshot.windows.map {
                PlanWindowWire(minutes: $0.minutes, used: $0.used, resets: $0.resetsAt.map(Self.ms), limit: $0.limit)
            }
            // A Claude turn's report names its session, as this ledger's request lines do.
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

    // MARK: Out

    /// The lines after `cursor` within the week, at most `pageMax`; plan lines only for an asker
    /// that takes them. Answered on the ledger's queue, after everything queued before it.
    package func since(_ cursor: Int?, id: String, plan: Bool) async -> UsageWire.Page {
        await withCheckedContinuation { done in
            queue.async { done.resume(returning: self.page(after: cursor, id: id, plan: plan)) }
        }
    }

    /// On `queue`: from the first line past `cursor` (binary search), a page of the lines an
    /// asker takes, then only as far as the next such line, to say whether more wait.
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
        // The last line of the week walked past, of either kind: with nothing more to send, the
        // cursor goes past it (an asker without plan lines skips them).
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

    /// Everything queued so far is done (tests, and a caller about to read the file).
    package func settle() async {
        await withCheckedContinuation { done in queue.async { done.resume() } }
    }

    // MARK: The file

    private static func key(_ provider: String, _ id: String) -> String { provider + "|" + id }
    private static func ms(_ date: Date) -> Int64 { Int64((date.timeIntervalSince1970 * 1000).rounded()) }

    /// A chat's login at `time` as Kore noted it: from what was read last, else read again (a chat
    /// started since), at most once a second.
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

    /// The file, once, on the queue; kept in number order whatever order it was written in.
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

    /// One line, appended in place.
    private func add(_ line: UsageLine) {
        lines.append(line)
        if !line.isPlan { ids.insert(Self.key(line.provider, line.id)) }
        let time = _now()
        // Past a week and a day, the file is written again without what's past the week: at
        // most once a day, as the first line left is then within the week.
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
