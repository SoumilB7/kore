import Foundation

public struct CodexTurnSettings: Sendable, Equatable {
    public let permissions: CodexSession.Permissions
    public let plan: Bool

    public init?(_ json: JSONValue) {
        let approval = (json["approvalPolicy"] ?? json["approval_policy"])?.string
        let reviewer = (json["approvalsReviewer"] ?? json["approvals_reviewer"])?.string
        let sandbox = (json["sandboxPolicy"] ?? json["sandbox_policy"])?["type"]?.string
        guard let approval, let sandbox else { return nil }
        let kind = sandbox.lowercased().replacingOccurrences(of: "-", with: "")
        if approval == "never" || kind == "dangerfullaccess" {
            permissions = .fullAccess
        } else if kind == "readonly" {
            permissions = .readOnly
        } else {
            permissions = reviewer == "auto_review" ? .approveForMe : .askForApproval
        }
        plan = (json["collaborationMode"] ?? json["collaboration_mode"])?["mode"]?.string == "plan"
    }
}

public struct CodexRollout: Sendable {
    public var turnSettings: [String: CodexTurnSettings] = [:]
    public var lastTokens: Int?
    public var contextWindow: Int?

    public init() {}
}

public struct CodexRolloutReader: Sendable {
    public struct Turn: Sendable {
        public let id: String
        public let start: Date?

        public init(id: String, start: Date?) {
            self.id = id
            self.start = start
        }
    }

    let path: String
    private var end: UInt64?
    private var carry = Data()
    private var settings: [String: CodexTurnSettings] = [:]
    private var tokensRead = false

    public init(path: String) {
        self.path = path
    }

    public mutating func read(_ turns: [Turn]) -> CodexRollout {
        var rollout = CodexRollout()
        let wantTokens = !tokensRead
        tokensRead = true
        var missing = Set(turns.map(\.id)).subtracting(settings.keys)
        let oldest = turns.compactMap(\.start).min()
        let cutoff = oldest.map { Data(Self.stamp.string(from: $0.addingTimeInterval(-60)).utf8) }
        var older = false
        var tokensFound = false

        if !(missing.isEmpty && !wantTokens), let handle = FileHandle(forReadingAtPath: path) {
            defer { try? handle.close() }
            var end = self.end ?? ((try? handle.seekToEnd()) ?? 0)
            while end > 0 && !(missing.isEmpty && (tokensFound || !wantTokens)) && !older {
                let start = end > Self.chunk ? end - Self.chunk : 0
                autoreleasepool {
                    try? handle.seek(toOffset: start)
                    var data = (try? handle.read(upToCount: Int(end - start))) ?? Data()
                    data.append(carry)
                    if start > 0 {
                        guard let first = data.firstIndex(of: 0x0A) else {
                            carry = data
                            return
                        }
                        carry = Data(data[..<first])
                        data = Data(data[(first + 1)...])
                    } else {
                        carry = Data()
                    }
                    for line in data.split(separator: 0x0A).reversed() {
                        let head = line.prefix(160)
                        if let cutoff, let time = Self.time(head), time.lexicographicallyPrecedes(cutoff) { older = true }
                        if head.range(of: Self.context) != nil {
                            guard let entry = try? JSONValue.parse(Data(line)), let payload = entry["payload"],
                                let turn = payload["turn_id"]?.string, settings[turn] == nil, let parsed = CodexTurnSettings(payload)
                            else { continue }
                            settings[turn] = parsed
                            missing.remove(turn)
                        } else if wantTokens, !tokensFound, head.range(of: Self.tokens) != nil {
                            guard let entry = try? JSONValue.parse(Data(line)), let info = entry["payload"]?["info"],
                                let used = info["last_token_usage"]?["total_tokens"]?.int
                            else { continue }
                            rollout.lastTokens = used
                            rollout.contextWindow = info["model_context_window"]?.int
                            tokensFound = true
                        }
                    }
                }
                end = start
            }
            self.end = end
        }
        rollout.turnSettings = settings.filter { id, _ in turns.contains { $0.id == id } }
        return rollout
    }

    private static let chunk: UInt64 = 1 << 20
    private static let context = Data(#""type":"turn_context""#.utf8)
    private static let tokens = Data(#""type":"token_count""#.utf8)
    private static let timestampKey = Data(#"{"timestamp":""#.utf8)

    private static func time(_ head: Data.SubSequence) -> Data.SubSequence? {
        guard head.starts(with: timestampKey) else { return nil }
        let from = head.startIndex + timestampKey.count
        guard head.endIndex - from >= 19 else { return nil }
        return head[from..<(from + 19)]
    }

    private static let stamp: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return f
    }()
}
