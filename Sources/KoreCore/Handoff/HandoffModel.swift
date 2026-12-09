import Foundation

public struct HandoffImage: Sendable, Hashable, Codable {
    public let mediaType: String
    public let data: String

    public init(mediaType: String, data: String) {
        self.mediaType = mediaType
        self.data = data
    }

    var dataURL: String { "data:\(mediaType);base64,\(data)" }

    public init?(dataURL: String) {
        guard dataURL.hasPrefix("data:"), let comma = dataURL.firstIndex(of: ","),
            dataURL[..<comma].hasSuffix(";base64")
        else { return nil }
        mediaType = String(dataURL[dataURL.index(dataURL.startIndex, offsetBy: 5)..<comma].dropLast(7))
        data = String(dataURL[dataURL.index(after: comma)...])
    }
}

public struct HandoffStep: Sendable, Hashable, Codable {
    public enum Kind: String, Sendable, Codable {
        case command, read, search, edit, write, delete, web, agent, plan, question, mcp, other
        case text
    }

    public enum Status: String, Sendable, Codable { case ok, error, interrupted }

    public var kind: Kind
    public var tool: String
    public var title: String
    public var detail: String
    public var output: String
    public var images: [HandoffImage]
    public var status: Status
    public var exitCode: Int?
    var callId: String?
    public var added = 0
    public var removed = 0

    public init(
        kind: Kind, tool: String, title: String, detail: String = "", output: String = "", images: [HandoffImage] = [],
        status: Status = .ok
    ) {
        self.kind = kind
        self.tool = tool
        self.title = title
        self.detail = detail
        self.output = output
        self.images = images
        self.status = status
    }
}

public struct HandoffTurn: Sendable, Hashable, Codable {
    public enum End: Sendable, Hashable, Codable {
        case done
        case interrupted
        case failed(String)
    }

    public var id: String
    public var prompt: String
    public var images: [HandoffImage] = []
    public var files: [String] = []
    public var steps: [HandoffStep] = []
    public var reply = ""
    public var end = End.done
    public var at: Date?
    public var lastItem: String
    var pdfs: [HandoffImage]?
    public var carriedAs: HandoffPlan.Level?

    public init(id: String, prompt: String, at: Date? = nil) {
        self.id = id
        self.prompt = prompt
        self.at = at
        lastItem = id
    }

    var finalText: String {
        reply.isEmpty ? steps.last { $0.kind == .text }?.output ?? "" : reply
    }

    mutating func say(_ text: String) {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        steps.append(HandoffStep(kind: .text, tool: "", title: "", output: text))
    }

    mutating func settleReply() {
        guard reply.isEmpty, let last = steps.last, last.kind == .text else { return }
        reply = last.output
        steps.removeLast()
    }
}

public struct HandoffSegment: Sendable, Codable {
    public var source: String
    public var product: String
    public var sessionId: String
    public var cwd: String?
    public var title: String?
    public var model: String?
    public var mode: String?
    public var effort: String?
    public var summary: String?
    public var turns: [HandoffTurn]
    public var unknown = 0
    public var earlier: Int? = 0

    public init(
        source: String, product: String, sessionId: String, model: String? = nil, summary: String? = nil, turns: [HandoffTurn] = []
    ) {
        self.source = source
        self.product = product
        self.sessionId = sessionId
        self.model = model
        self.summary = summary
        self.turns = turns
    }

    var firstItem: String? { turns.first?.id }
    public var lastItem: String? { turns.last?.lastItem }
    public var isEmpty: Bool { turns.isEmpty && summary == nil }
    public var shownTitle: String {
        if let title, !title.isEmpty { return title }
        let prompt = turns.first { !$0.prompt.isEmpty }?.prompt ?? ""
        return HandoffRender.oneLine(prompt).isEmpty ? product : HandoffRender.oneLine(prompt)
    }
}
