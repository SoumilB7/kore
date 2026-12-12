import Foundation

public struct CodexAgentThread: Sendable {
    public var nickname: String?
    public var role: String?
    public var forked: Bool?
    public var result: String?
    public var tokens: Int?
    public var duration: Duration?
    public var path: String?
    public var size: UInt64 = 0
    public var modified: Date?
    public var lastEnd: End?

    public enum End: Sendable { case completed, aborted }

    public init(nickname: String? = nil, role: String? = nil) {
        self.nickname = nickname
        self.role = role
    }

    public mutating func readOutcome(rollout path: String) {
        self.path = path
        guard let handle = FileHandle(forReadingAtPath: path) else { return }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        self.size = size
        modified = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
        try? handle.seek(toOffset: size > 65_536 ? size - 65_536 : 0)
        guard let data = try? handle.readToEnd() else { return }
        let complete = Data(#""type":"task_complete""#.utf8)
        let count = Data(#""type":"token_count""#.utf8)
        let started = Data(#""type":"task_started""#.utf8)
        let aborted = Data(#""type":"turn_aborted""#.utf8)
        var sawComplete = false
        var sawLast = false
        lastEnd = nil
        for line in data.split(separator: 0x0A).reversed() where !sawComplete || tokens == nil || !sawLast {
            let head = line.prefix(160)
            if !sawLast {
                if head.range(of: complete) != nil {
                    lastEnd = .completed
                } else if head.range(of: aborted) != nil {
                    lastEnd = .aborted
                }
                sawLast = lastEnd != nil || head.range(of: started) != nil
            }
            if !sawComplete, head.range(of: complete) != nil, let payload = try? JSONValue.parse(Data(line))["payload"] {
                sawComplete = true
                result = payload["last_agent_message"]?.string
                duration = payload["duration_ms"]?.int.map { .milliseconds($0) }
            } else if tokens == nil, head.range(of: count) != nil, let payload = try? JSONValue.parse(Data(line))["payload"] {
                tokens = payload["info"]?["total_token_usage"]?["total_tokens"]?.int
            }
        }
    }

    public func outcome(at now: Date = Date(), quiet: TimeInterval = AgentOutcome.quietLimit) -> AgentOutcome {
        switch lastEnd {
        case .completed?: return .finished
        case .aborted?: return .stopped
        case nil:
            guard let modified, now.timeIntervalSince(modified) <= quiet else { return .stopped }
            return .running
        }
    }
}

extension CodexSession {
    public func agentThreads(_ ids: [String]) async -> [String: CodexAgentThread] {
        await withTaskGroup(of: (String, CodexAgentThread?).self) { group in
            for id in Set(ids) {
                group.addTask {
                    guard let (info, path) = await self.agentThread(id) else { return (id, nil) }
                    var thread = info
                    if let path { thread.readOutcome(rollout: path) }
                    return (id, thread)
                }
            }
            var threads: [String: CodexAgentThread] = [:]
            for await (id, thread) in group { threads[id] = thread }
            return threads
        }
    }

    private func agentThread(_ id: String) async -> (CodexAgentThread, String?)? {
        guard let thread = try? await threadInfo(id), thread["id"] != nil else { return nil }
        var info = CodexAgentThread(nickname: thread["agentNickname"]?.string, role: thread["agentRole"]?.string)
        info.forked = Self.forked(thread)
        return (info, thread["path"]?.string)
    }

    public static func forked(_ thread: JSONValue) -> Bool? {
        guard thread["parentThreadId"]?.string != nil else { return nil }
        return thread["forkedFromId"]?.string != nil
    }

    public func agentForked(_ id: String) async -> Bool? {
        guard let thread = try? await threadInfo(id) else { return nil }
        return Self.forked(thread)
    }
}
