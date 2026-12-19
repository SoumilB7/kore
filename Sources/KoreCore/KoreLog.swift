import Foundation

public final class KoreLog: @unchecked Sendable {
    public enum Level: Int, Comparable, Sendable, CaseIterable {
        case debug, info, warn, error

        public var name: String {
            switch self {
            case .debug: "debug"
            case .info: "info"
            case .warn: "warn"
            case .error: "error"
            }
        }

        public init?(name: String) {
            guard let level = Self.allCases.first(where: { $0.name == name.lowercased() }) else { return nil }
            self = level
        }

        public static func < (a: Level, b: Level) -> Bool { a.rawValue < b.rawValue }
    }

    private let url: URL?
    private let limit: UInt64
    private let prunes: Bool
    private let queue: DispatchQueue
    private let now: @Sendable () -> Date
    public let level: Level
    private var pending: [(Date, Level, String)] = []
    private var scheduled = false
    private var handle: FileHandle?
    private var size: UInt64 = 0
    private let throttleLock = NSLock()
    private var throttle = LogThrottle()

    public init(
        url: URL?, limit: UInt64 = 5 << 20, level: Level = KoreLog.threshold, prunes: Bool = false, now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.url = url
        self.limit = limit
        self.level = level
        self.prunes = prunes
        self.now = now
        queue = DispatchQueue(label: "Kore.log.\(url?.lastPathComponent ?? "off")", qos: .utility)
    }

    public var enabled: Bool { url != nil }

    public func writes(_ level: Level) -> Bool { url != nil && level >= self.level }

    public static let threshold: Level = ProcessInfo.processInfo.environment["KORE_LOG_LEVEL"].flatMap(Level.init(name:)) ?? .info

    public static func named(_ name: String) -> KoreLog {
        lock.withLock {
            if let log = logs[name] { return log }
            if logs.isEmpty, let folder { prune(folder) }
            let log = KoreLog(url: folder?.appendingPathComponent(name + ".log"), prunes: true)
            logs[name] = log
            return log
        }
    }

    static let retired: Set<String> = ["relay", "remote-activity", "phone-addon"]

    static func prune(_ folder: URL, ttl: TimeInterval = 7 * 86400, cap: UInt64 = 50 << 20, now: Date = Date(), live: Bool = true) {
        let files = FileManager.default
        let keys: [URLResourceKey] = [.contentModificationDateKey, .creationDateKey, .fileSizeKey]
        func entries() -> [(url: URL, modified: Date, created: Date, size: UInt64)] {
            ((try? files.contentsOfDirectory(at: folder, includingPropertiesForKeys: keys)) ?? []).compactMap { url in
                guard url.lastPathComponent.contains(".log"), let values = try? url.resourceValues(forKeys: Set(keys)) else { return nil }
                return (url, values.contentModificationDate ?? now, values.creationDate ?? now, UInt64(values.fileSize ?? 0))
            }
        }
        for entry in entries() where retired.contains(String(entry.url.lastPathComponent.prefix { $0 != "." })) {
            try? files.removeItem(at: entry.url)
        }
        if live {
            for entry in entries() where entry.url.pathExtension == "log" && now.timeIntervalSince(entry.created) > ttl {
                let older = entry.url.appendingPathExtension("1")
                try? files.removeItem(at: older)
                try? files.moveItem(at: entry.url, to: older)
            }
        }
        let all = entries()
        var kept = all.filter { live || $0.url.pathExtension != "log" }.sorted { $0.modified < $1.modified }
        kept.removeAll { entry in
            guard now.timeIntervalSince(entry.modified) > ttl else { return false }
            try? files.removeItem(at: entry.url)
            return true
        }
        var total = kept.reduce(0) { $0 + $1.size } + (live ? 0 : all.filter { $0.url.pathExtension == "log" }.reduce(0) { $0 + $1.size })
        for entry in kept where total > cap {
            try? files.removeItem(at: entry.url)
            total -= entry.size
        }
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var logs: [String: KoreLog] = [:]

    static let folder: URL? = {
        let env = ProcessInfo.processInfo.environment
        if let path = env["KORE_LOG_DIR"] {
            return ["", "0", "off", "no"].contains(path.lowercased()) ? nil : URL(fileURLWithPath: path)
        }
        if keepsNothing { return nil }
        return KoreFolders.logs
    }()

    package static let isTestProcess: Bool = {
        let env = ProcessInfo.processInfo.environment
        let process = ProcessInfo.processInfo.processName
        return process == "xctest" || process.hasPrefix("swiftpm-testing-helper") || process.hasPrefix("kore-storylines")
            || Bundle.main.bundlePath.hasSuffix(".xctest")
            || env["XCTestConfigurationFilePath"] != nil
    }()

    package static let keepsNothing: Bool = isTestProcess || ProcessInfo.processInfo.processName == "kore-host"

    public func write(_ event: String, _ fields: KeyValuePairs<String, String?>) {
        write(.info, event, fields)
    }

    public func write(_ level: Level, _ event: String, _ fields: KeyValuePairs<String, String?>) {
        guard writes(level) else { return }
        enqueue(now(), level, Self.body(event, Self.safe(fields)))
    }

    public func write(_ level: Level, _ event: String, _ fields: [(key: String, value: String?)]) {
        guard writes(level) else { return }
        enqueue(now(), level, Self.body(event, Self.safe(fields)))
    }

    public func throttled(_ event: String, key: String? = nil, every: TimeInterval = 10, _ fields: KeyValuePairs<String, String?> = [:]) {
        if writes(.debug) { return write(.debug, event, fields) }
        guard writes(.info) else { return }
        let at = now()
        guard let count = throttleLock.withLock({ throttle.pass(key ?? event, at: at, every: every) }) else { return }
        enqueue(at, .info, Self.body(event, Self.safe(fields) + [("n", String(count))]))
    }

    private func enqueue(_ at: Date, _ level: Level, _ line: String) {
        queue.async { [self] in
            pending.append((at, level, line))
            if pending.count >= 256 {
                flushNow()
            } else if !scheduled {
                scheduled = true
                queue.asyncAfter(deadline: .now() + 1) { [self] in flushNow() }
            }
        }
    }

    public func sync() {
        queue.sync { flushNow() }
    }

    public static func syncAll() {
        for log in lock.withLock({ Array(logs.values) }) { log.sync() }
    }

    public static func body(_ event: String, _ fields: [(String, String)]) -> String {
        var line = event
        for (key, value) in fields { line += " " + key + "=" + Self.value(value, limit: frameKeys.contains(key) ? 600 : 120) }
        return line
    }

    public static func line(at date: Date, _ level: Level, _ body: String, stamp: ISO8601DateFormatter = stamper()) -> String {
        stamp.string(from: date) + " " + level.name + " " + body
    }

    public static func split(_ line: Substring) -> (stamp: Substring, body: Substring)? {
        guard let cut = line.firstIndex(where: { $0 == " " || $0 == "\t" }) else { return nil }
        let rest = line[line.index(after: cut)...]
        guard line[cut] == " " else { return (line[..<cut], rest) }
        guard let space = rest.firstIndex(of: " "), Level(name: String(rest[..<space])) != nil else { return nil }
        return (line[..<cut], rest[rest.index(after: space)...])
    }

    public static func stamper() -> ISO8601DateFormatter {
        let stamp = ISO8601DateFormatter()
        stamp.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return stamp
    }

    public static func value(_ text: String, limit: Int = 120) -> String {
        let flat = String(text.prefix(limit).map { $0.isNewline || $0 == "\t" ? " " : $0 })
        let plain = !flat.isEmpty && !flat.contains { $0 == " " || $0 == "\"" || $0 == "=" || $0 == "\\" }
        if plain { return flat }
        return "\"" + flat.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    public static let keys: Set<String> = [
        "cli", "chat", "turn", "id", "agent", "parent", "pid", "host", "box", "device", "node", "grant", "login", "tier", "caller",
        "group", "folder", "path", "tab", "provider", "model", "phone", "by", "alias", "old", "target",
        "action", "kind", "type", "mode", "method", "state", "from", "to", "source", "via", "trigger", "result", "outcome", "reason",
        "cause", "code", "errno", "error", "end", "route", "launch", "read", "what", "item", "command", "step", "limit", "on", "off",
        "ok", "open", "live", "enabled", "custom", "visible", "active", "shown", "asked", "late", "corrected", "duplicate", "following",
        "immediate", "unfolded", "joined", "held", "kept", "made", "prepared", "resumed", "dropped", "how", "claim", "control", "all",
        "sheet", "used", "kore", "version", "build", "last_event", "signal", "status", "stderr", "at", "video", "cmd",
        "n", "count", "rows", "lines", "bytes", "files", "tabs", "chats", "items", "kinds", "sections", "tools", "agents", "in_tok",
        "out_tok", "cache_tok", "ms", "s", "dur_ms", "busy", "frames", "frames2", "shown_ms", "quiet", "attempt", "tried", "stderr_bytes", "size", "height",
        "offset", "tops", "first_top", "remounts", "drawn", "ak_height", "ak_y", "ak_visible", "mb", "now", "layers", "images", "heap",
        "commands", "axis", "snap", "aim", "frames3", "owner", "pids", "footprint_mb", "grew_mb", "wrote_mb", "rate_mb", "disk_rate_mb",
        "left_s", "disk_left_s", "pressured_s", "pressure", "free_pct", "disk_mb", "swap_mb", "mem_left_mb", "report",
    ]

    static let frameKeys: Set<String> = ["frames", "frames2", "frames3"]

    static let pathKeys: Set<String> = ["path", "folder"]

    public static func safe(_ fields: KeyValuePairs<String, String?>) -> [(String, String)] {
        safe(fields.map { (key: $0.key, value: $0.value) })
    }

    public static func safe(_ fields: [(key: String, value: String?)]) -> [(String, String)] {
        fields.compactMap { key, value in value.flatMap { safe(key, $0) }.map { (key, $0) } }
    }

    static func safe(_ key: String, _ value: String) -> String? {
        guard keys.contains(key) else { return nil }
        if pathKeys.contains(key), value.contains("/") {
            let last = value.split(separator: "/").last.map(String.init) ?? "/"
            return redacted(last) + "#" + hash(value)
        }
        if value.contains("@"), email.firstMatch(in: value, range: NSRange(value.startIndex..., in: value)) != nil { return "h" + hash(value) }
        return redacted(value)
    }

    private static let email = try! NSRegularExpression(pattern: #"[A-Za-z0-9._%+\-]+@[A-Za-z0-9\-]+(\.[A-Za-z0-9\-]+)*\.[A-Za-z]{2,}"#)

    public static func redacted(_ text: String) -> String {
        let text = String(text.prefix(512))
        guard text.contains(where: { $0 == "-" || $0 == "_" || $0 == "." || $0 == " " || $0 == "A" }) else { return text }
        let range = NSRange(text.startIndex..., in: text)
        return tokens.stringByReplacingMatches(in: text, range: range, withTemplate: "[redacted]")
    }

    private static let tokens: NSRegularExpression = {
        let shapes = [
            #"sk-[A-Za-z0-9_\-]{6,}"#, #"gh[pousr]_[A-Za-z0-9]{6,}"#, #"github_pat_[A-Za-z0-9_]{6,}"#, #"xox[abprs]-[A-Za-z0-9\-]{6,}"#,
            #"(?i:bearer)\s+[A-Za-z0-9._~+/=\-]+"#, #"AKIA[0-9A-Z]{12,}"#, #"eyJ[A-Za-z0-9_\-]{6,}\.[A-Za-z0-9_\-]+(\.[A-Za-z0-9_\-]*)?"#,
        ]
        return try! NSRegularExpression(pattern: shapes.joined(separator: "|"))
    }()

    public static func hash(_ text: String) -> String {
        var value: UInt32 = 2_166_136_261
        for byte in text.utf8 { value = (value ^ UInt32(byte)) &* 16_777_619 }
        return String(format: "%06x", value & 0xFF_FFFF)
    }

    private func flushNow() {
        scheduled = false
        guard let url, !pending.isEmpty else { return }
        let stamp = Self.stamper()
        let data = Data(pending.map { Self.line(at: $0.0, $0.1, $0.2, stamp: stamp) + "\n" }.joined().utf8)
        pending.removeAll(keepingCapacity: true)
        if handle == nil { open(url) }
        if size > 0, size + UInt64(data.count) > limit {
            try? handle?.close()
            handle = nil
            let older = url.appendingPathExtension("1")
            try? FileManager.default.removeItem(at: older)
            try? FileManager.default.moveItem(at: url, to: older)
            if prunes { Self.prune(url.deletingLastPathComponent(), now: now(), live: false) }
            open(url)
        }
        guard let handle else { return }
        do {
            try handle.write(contentsOf: data)
            size += UInt64(data.count)
        } catch {
            try? handle.close()
            self.handle = nil
        }
    }

    private func open(_ url: URL) {
        let manager = FileManager.default
        try? manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if !manager.fileExists(atPath: url.path) { manager.createFile(atPath: url.path, contents: nil) }
        handle = try? FileHandle(forWritingTo: url)
        size = (try? handle?.seekToEnd()) ?? 0
    }
}

struct LogThrottle: Sendable {
    private var last: [String: (at: Date, held: Int)] = [:]

    public init() {}

    public mutating func pass(_ key: String, at now: Date, every: TimeInterval) -> Int? {
        if let seen = last[key], now.timeIntervalSince(seen.at) < every {
            last[key] = (seen.at, seen.held + 1)
            return nil
        }
        let count = (last[key]?.held ?? 0) + 1
        last[key] = (now, 0)
        return count
    }
}
