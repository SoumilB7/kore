import Foundation

package struct ActiveCommand: Identifiable, Sendable, Equatable, Codable {
    package enum Kind: String, Sendable, Equatable, Codable {
        case shell = "shell"
        case foreground = "foreground"
        case monitor = "monitor"
        case scheduled = "scheduled"
    }

    package enum Actor: String, Sendable, Equatable, Codable {
        case user = "user"
        case agent = "agent"
        case unknown = "unknown"
    }

    package enum State: Sendable, Equatable {
        case running
        case completed
        case failed(exit: Int?)
        case stopped(by: Actor)
        case interrupted
        case timedOut
        case ended
        case fired
        case deleted(by: Actor)
        case expired

        package var isLive: Bool { self == .running }
    }

    package enum Output: Sendable, Equatable {
        case none
        case file(String)
        case stream
    }

    package struct Process: Sendable, Equatable, Codable {
        package var id: String
        package var osPid: Int?
        package var cpuPercent: Double?
        package var memoryKB: Int?

        package init(id: String, osPid: Int? = nil, cpuPercent: Double? = nil, memoryKB: Int? = nil) {
            self.id = id
            self.osPid = osPid
            self.cpuPercent = cpuPercent
            self.memoryKB = memoryKB
        }
    }

    package struct Schedule: Sendable, Equatable, Codable {
        package var cron: String
        package var human: String?
        package var recurring: Bool
        var durable: Bool
        package var next: Date?
        var lastFired: Date?
        package var expires: Date?

        package init(
            cron: String, human: String? = nil, recurring: Bool, durable: Bool = false, next: Date? = nil, lastFired: Date? = nil,
            expires: Date? = nil
        ) {
            self.cron = cron
            self.human = human
            self.recurring = recurring
            self.durable = durable
            self.next = next
            self.lastFired = lastFired
            self.expires = expires
        }
    }

    package let id: String
    package var kind: Kind
    package var title: String
    package var command: String?
    package var folder: String?
    package var startedAt: Date?
    package var owner: AgentID
    package var toolId: String?
    package var state: State = .running
    package var endedAt: Date?
    package var backgroundedAt: Date?
    package var output: Output = .none
    package var lastOutputAt: Date?
    package var process: Process?
    package var schedule: Schedule?
    package var summary: String?
    package var stopping = false
    package var failure: String?

    package init(
        id: String, kind: Kind, title: String, command: String? = nil, folder: String? = nil, startedAt: Date?, owner: AgentID,
        toolId: String? = nil, output: Output = .none, process: Process? = nil, schedule: Schedule? = nil
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.command = command
        self.folder = folder
        self.startedAt = startedAt
        self.owner = kind == .scheduled ? .main : owner
        self.toolId = toolId
        self.output = output
        self.process = process
        self.schedule = schedule
    }

    package var isLive: Bool { state.isLive }

    package var canStop: Bool { isLive && kind != .scheduled }

    package var canBackground: Bool { isLive && kind == .foreground }

    package var duration: TimeInterval? {
        guard let startedAt, let endedAt else { return nil }
        return max(0, endedAt.timeIntervalSince(startedAt))
    }
}

package enum CommandChange: Sendable, Equatable {
    case backgrounded(at: Date)
    case process(ActiveCommand.Process)
    case outputFile(String)
    case fired(at: Date, next: Date?)
    case summary(String)
    case stopping
    case actionFailed(String)
}
