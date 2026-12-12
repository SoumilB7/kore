import Foundation

public protocol HandoffFormat: Sendable {
    var id: String { get }
    var product: String { get }
    var store: URL { get }
    func identify(_ head: HandoffHead) -> HandoffIdentity?
    func read(_ file: URL, identity: HandoffIdentity, window: Int?) throws -> HandoffSegment
}

public struct HandoffHead: Sendable {
    public let file: URL
    public let lines: [JSONValue?]

    public init(file: URL, maxLines: Int = 200, maxBytes: Int = 4 << 20) {
        self.file = file
        var data = Data()
        var complete = false
        var breaks = 0
        if let handle = try? FileHandle(forReadingFrom: file) {
            defer { try? handle.close() }
            while data.count < maxBytes, breaks < maxLines {
                guard let more = try? handle.read(upToCount: 256 << 10), !more.isEmpty else {
                    complete = true
                    break
                }
                breaks += more.count { $0 == 0x0A }
                data += more
            }
        }
        var lines = data.jsonLines()
        if !complete, data.last != 0x0A { lines = lines.dropLast() }
        self.lines = lines.prefix(maxLines).map { try? JSONValue.parse($0) }
    }

    public init(file: URL, lines: [JSONValue?]) {
        self.file = file
        self.lines = lines
    }

    public var allObjects: Bool { !lines.isEmpty && lines.allSatisfy { $0?.object != nil } }
}

public struct HandoffIdentity: Sendable, Equatable {
    public let format: String
    public let product: String
    public let file: URL
    public let sessionId: String
    public let cwd: String?
    public let title: String?

    public init(format: String, product: String, file: URL, sessionId: String, cwd: String? = nil, title: String? = nil) {
        self.format = format
        self.product = product
        self.file = file
        self.sessionId = sessionId
        self.cwd = cwd
        self.title = title
    }
}

public enum HandoffFormats {
    public static let all: [any HandoffFormat] = [ClaudeTranscriptFormat(), CodexRolloutFormat()]

    public static func format(_ id: String) -> (any HandoffFormat)? { all.first { $0.id == id } }

    public static func identify(_ file: URL, quick: Bool = false) -> HandoffIdentity? {
        guard (try? file.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { return nil }
        let stamp = quick ? Self.stamp(file) : ""
        if quick, let known = lock.withLock({ sniffed[file.path] }), known.stamp == stamp { return known.identity }
        let head = quick ? HandoffHead(file: file, maxLines: 40, maxBytes: 512 << 10) : HandoffHead(file: file)
        let identity = all.lazy.compactMap { $0.identify(head) }.first
        if quick { lock.withLock { sniffed[file.path] = (stamp, identity) } }
        return identity
    }

    nonisolated(unsafe) private static var sniffed: [String: (stamp: String, identity: HandoffIdentity?)] = [:]

    public static func read(_ file: URL, window: Int? = nil) -> HandoffSegment? {
        try? check(file, window: window).get()
    }

    public static func check(_ file: URL, window: Int? = nil) -> Result<HandoffSegment, HandoffReadError> {
        let stamp = Self.stamp(file) + "/\(window ?? 0)"
        if let cached = lock.withLock({ last }), cached.file == file, cached.stamp == stamp { return .success(cached.segment) }
        guard let identity = identify(file), let format = format(identity.format) else {
            return .failure(HandoffReadError("Not a chat format Kore knows"))
        }
        let segment: HandoffSegment
        do {
            segment = try format.read(file, identity: identity, window: window)
        } catch let error as HandoffReadError {
            return .failure(error)
        } catch {
            return .failure(HandoffReadError("Couldn't read the file"))
        }
        guard !segment.isEmpty else { return .failure(HandoffReadError("No turns in this file")) }
        lock.withLock { last = (file, stamp, segment) }
        return .success(segment)
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var last: (file: URL, stamp: String, segment: HandoffSegment)?

    private static func stamp(_ file: URL) -> String {
        let values = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        return "\(values?.fileSize ?? -1)/\(values?.contentModificationDate?.timeIntervalSince1970 ?? 0)"
    }
}

public struct HandoffReadError: Error, CustomStringConvertible {
    public let description: String

    public init(_ description: String) { self.description = description }
}

enum HandoffHarness {
    static let tags: Set<String> = [
        "system-reminder", "local-command-stdout", "local-command-stderr", "local-command-caveat", "command-name",
        "command-message", "command-args", "task-notification", "user-prompt-submit-hook", "bash-input", "bash-stdout",
        "bash-stderr", "environment_context", "user_instructions", "permissions", "turn_aborted", "user_shell_command",
        "INSTRUCTIONS", "subagent_notification", "collaboration_mode", "ide_selection", "ide_opened_file",
        "new-diagnostics", "persisted-output", "skill", "personality_spec", "app-context", "model_switch",
    ]

    static func isHarness(_ text: String) -> Bool {
        let text = text.drop(while: \.isWhitespace)
        guard text.first == "<" else { return false }
        let name = text.dropFirst().prefix { !($0 == ">" || $0 == " " || $0 == "/") }
        return tags.contains(String(name))
    }

    static func command(_ text: String) -> String? {
        guard let name = value("command-name", in: text), !name.isEmpty else { return nil }
        let args = value("command-args", in: text) ?? ""
        let command = name.hasPrefix("/") ? name : "/" + name
        return args.isEmpty ? command : command + " " + args
    }

    static func value(_ tag: String, in text: String) -> String? {
        guard let open = text.range(of: "<\(tag)>"), let close = text.range(of: "</\(tag)>", range: open.upperBound..<text.endIndex)
        else { return nil }
        return text[open.upperBound..<close.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
