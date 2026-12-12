import Foundation

public struct HandoffPlan: Sendable, Codable {
    public enum Level: String, Sendable, Codable { case full, condensed, bare }

    public struct Entry: Sendable, Codable {
        public let turn: HandoffTurn
        public let level: Level
    }

    public let source: String
    public let product: String
    public let sessionId: String
    public let model: String?
    public let summary: String?
    public let entries: [Entry]
    public let notCarried: Int
    public var notCarriedKnown = true
    public let notCarriedFrom: Date?
    public let notCarriedTo: Date?
    public let unknown: Int
    let cutoff: String?
    public var tokens: Int
    public let budget: Int
    var sourceFolder: String?
    var earlierRequests: [String]?

    public func count(_ level: Level) -> Int { entries.count { $0.level == level } }
    public var carried: Int { entries.count }
    public var isEmpty: Bool { entries.isEmpty && summary == nil }
}

public struct HandoffBudget: Sendable {
    public static let share = 0.4
    static let charsPerToken = 4
    static let imageTokens = 1500
    static let codexWindow = 258_400

    static func codexWindow(model: String?) -> Int {
        guard let model else { return codexWindow }
        let known = UserDefaults.standard.integer(forKey: "codexWindow." + model)
        return known > 0 ? known : codexWindow
    }

    public static func rememberCodexWindow(_ window: Int, model: String) {
        guard window > 0, UserDefaults.standard.integer(forKey: "codexWindow." + model) != window else { return }
        UserDefaults.standard.set(window, forKey: "codexWindow." + model)
    }
    static let summaryShare = 0.3

    static func claudeWindow(model: String?) -> Int {
        model?.lowercased().contains("[1m]") == true ? 1_000_000 : 200_000
    }

    static let limits: [(HandoffPlan.Level, Double)] = [(.full, 0.6), (.condensed, 0.9), (.bare, 1.0)]

    public let tokens: Int
    private(set) var used: Int
    private var step = 0
    private var taken: [HandoffPlan.Entry] = []
    private var stopped = false
    private var summary: String?

    public init(window: Int) {
        tokens = Int(Double(window) * Self.share)
        used = Self.estimate(HandoffRender.noteAllowance)
    }

    public mutating func carry(summary: String, from product: String) {
        let summary = HandoffRender.cut(summary, to: Int(Double(tokens) * Self.summaryShare) * Self.charsPerToken)
        self.summary = summary
        used += Self.estimate(HandoffRender.summary(summary, from: product))
    }

    @discardableResult
    public mutating func offer(_ turn: HandoffTurn) -> Bool {
        guard !stopped else { return false }
        while step < Self.limits.count {
            let (kind, share) = Self.limits[step]
            let cost = Self.cost(HandoffRender.turn(turn, kind))
            if used + cost <= Int(Double(tokens) * share) {
                take(turn, kind, cost)
                return true
            }
            step += 1
        }
        if taken.isEmpty {
            take(turn, .bare, Self.cost(HandoffRender.turn(turn, .bare)))
            return true
        }
        stopped = true
        return false
    }

    var isFull: Bool { stopped }

    public var level: HandoffPlan.Level { Self.limits[min(step, Self.limits.count - 1)].0 }

    private mutating func take(_ turn: HandoffTurn, _ level: HandoffPlan.Level, _ cost: Int) {
        taken.append(HandoffPlan.Entry(turn: turn, level: level))
        used += cost
    }

    public func plan(_ segment: HandoffSegment, notCarried: Int, from: Date? = nil, to: Date? = nil) -> HandoffPlan {
        var plan = HandoffPlan(
            source: segment.source, product: segment.product, sessionId: segment.sessionId, model: segment.model,
            summary: summary, entries: taken.reversed(), notCarried: notCarried + (segment.earlier ?? 0), notCarriedFrom: from,
            notCarriedTo: to, unknown: segment.unknown, cutoff: segment.lastItem ?? taken.first?.turn.lastItem, tokens: used,
            budget: tokens)
        plan.notCarriedKnown = segment.earlier != nil
        plan.sourceFolder = segment.cwd
        return plan
    }

    public static func plan(_ segment: HandoffSegment, window: Int) -> HandoffPlan {
        let first = fit(segment, window: window, reserve: 0)
        guard segment.summary == nil, first.left > 0 else { return first.plan }
        let room = Int(Double(Int(Double(window) * share)) * requestsShare)
        let reserve = min(room, lines(segment.turns[..<first.left], room: room).cost)
        var (plan, left) = fit(segment, window: window, reserve: reserve)
        let requests = lines(segment.turns[..<left], room: reserve)
        plan.earlierRequests = requests.lines
        plan.tokens += requests.cost
        return plan
    }

    private static func fit(_ segment: HandoffSegment, window: Int, reserve: Int) -> (plan: HandoffPlan, left: Int) {
        var budget = HandoffBudget(window: window)
        budget.used += reserve
        if let summary = segment.summary { budget.carry(summary: summary, from: segment.product) }
        var index = segment.turns.endIndex
        while index > segment.turns.startIndex, budget.offer(segment.turns[index - 1]) { index -= 1 }
        let left = segment.turns[..<index]
        var plan = budget.plan(segment, notCarried: left.count, from: left.first?.at, to: left.last?.at)
        plan.tokens -= reserve
        return (plan, left.count)
    }

    private static func lines(_ turns: ArraySlice<HandoffTurn>, room: Int) -> (lines: [String], cost: Int) {
        var cost = estimate("Your earlier requests in this chat, oldest first (their turns aren't carried):")
        var kept: [String] = []
        for turn in turns.reversed() {
            let line = HandoffRender.oneLine(turn.prompt, limit: requestChars)
            guard !line.isEmpty, cost + estimate(line) + 1 <= room else { continue }
            cost += estimate(line) + 1
            kept.append(line)
        }
        return (kept.reversed(), kept.isEmpty ? 0 : cost)
    }

    static let requestChars = 300
    static let requestsShare = 0.15

    static func estimate(_ text: String) -> Int { (text.utf8.count + charsPerToken - 1) / charsPerToken }

    static func cost(_ turn: HandoffRender.Turn) -> Int {
        estimate(turn.user) + turn.images.count * imageTokens + turn.pdfs.reduce(0) { $0 + $1.data.utf8.count / 30 }
            + turn.assistant.reduce(0) { $0 + estimate($1) }
    }
}

public enum HandoffRender {
    public struct Turn: Sendable, Equatable {
        public let user: String
        public let images: [HandoffImage]
        var pdfs: [HandoffImage] = []
        public let assistant: [String]
    }

    static let head = 2000
    static let tail = 1000

    static let messageChars = 80_000
    static let documentChars = 20_000
    static let toolImages = 3

    public static func turn(_ turn: HandoffTurn, _ level: HandoffPlan.Level) -> Turn {
        var user = cut(turn.prompt, to: messageChars)
        let files = level == .full ? turn.files : turn.files.map { String($0.prefix { $0 != "\n" }) }
        let extras = files + (level == .full ? [] : turn.images.map { _ in "[image]" })
        if !extras.isEmpty { user += (user.isEmpty ? "" : "\n\n") + extras.joined(separator: "\n") }
        if user.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && (level != .full || turn.images.isEmpty) {
            user = "(continued)"
        }
        var blocks: [String] = []
        let calls = turn.steps.filter { $0.kind != .text }
        switch level {
        case .full: blocks = turn.steps.map { $0.kind == .text ? cut($0.output, to: messageChars) : step($0) }
        case .condensed: if !calls.isEmpty { blocks = [condensed(calls)] }
        case .bare: break
        }
        if level == .full, turn.reply.isEmpty, turn.end == .done, turn.steps.contains(where: { $0.kind == .text }) {
        } else {
            blocks.append(cut(reply(turn, full: level == .full), to: messageChars))
        }
        let made = level == .full ? Array(turn.steps.flatMap(\.images).suffix(toolImages)) : []
        return Turn(user: user, images: level == .full ? turn.images + made : [], pdfs: level == .full ? turn.pdfs ?? [] : [], assistant: blocks)
    }

    public static func step(_ step: HandoffStep) -> String {
        let detail = step.detail.isEmpty ? step.title : cut(step.detail)
        var result: String
        switch step.status {
        case .interrupted: result = step.output.isEmpty ? "(interrupted before it finished)" : cut(step.output) + "\n(interrupted)"
        case .error: result = step.output.isEmpty ? "(failed)" : cut(step.output)
        case .ok: result = step.output.isEmpty ? "ok" : cut(step.output)
        }
        if !step.images.isEmpty {
            let image = step.kind == .read ? "[image: \(step.title)]" : "[image]"
            result += "\n" + Array(repeating: image, count: step.images.count).joined(separator: " ")
        }
        return "[external_agent_tool_call: \(step.tool)]\n\(detail)\n[/external_agent_tool_call]\n"
            + "[external_agent_tool_result]\n\(result)\n[/external_agent_tool_result]"
    }

    static func condensed(_ steps: [HandoffStep]) -> String {
        var lines: [String] = []
        var edits: [HandoffStep] = []
        func flushEdits() {
            guard !edits.isEmpty else { return }
            let files = edits.map { "\($0.title) +\($0.added) −\($0.removed)" }
            lines.append(edits.count == 1 ? "- edited \(files[0])" : "- edited \(edits.count) files: " + files.joined(separator: ", "))
            edits = []
        }
        for step in steps {
            if step.kind == .edit || step.kind == .write {
                edits.append(step)
                continue
            }
            flushEdits()
            lines.append("- " + line(step))
        }
        flushEdits()
        return "[external_agent_steps, shortened]\n" + lines.joined(separator: "\n") + "\n[/external_agent_steps]"
    }

    static func line(_ step: HandoffStep) -> String {
        let status =
            switch step.status {
            case .ok: step.exitCode.map { " (exit \($0))" } ?? ""
            case .error: step.exitCode.map { " (exit \($0))" } ?? " (failed)"
            case .interrupted: " (interrupted)"
            }
        let title = oneLine(step.title)
        let said: String =
            switch step.kind {
            case .command: "ran `\(title)`"
            case .read: "read \(title)"
            case .search: "searched \(title)"
            case .edit, .write: "edited \(title)"
            case .delete: "deleted \(title)"
            case .web: "web: \(title)"
            case .agent: title
            case .plan: "updated the plan"
            case .question: "asked the user: \(title)"
            case .mcp, .other: "used \(step.tool): \(title)"
            case .text: oneLine(step.output)
            }
        return said + status
    }

    static func reply(_ turn: HandoffTurn, full: Bool = false) -> String {
        let reply = (full ? turn.reply : turn.finalText).trimmingCharacters(in: .whitespacesAndNewlines)
        switch turn.end {
        case .done: return reply.isEmpty ? "(no reply)" : reply
        case .interrupted: return reply.isEmpty ? "(the user interrupted this turn)" : reply + "\n\n(the user interrupted this turn)"
        case .failed(let reason):
            let failed = "(the request failed: \(oneLine(reason)))"
            return reply.isEmpty ? failed : reply + "\n\n" + failed
        }
    }

    public static func note(_ plan: HandoffPlan, folder: URL? = nil, folderHasInstructions: Bool = false) -> String {
        let source = plan.product
        let model = plan.model.map { " (\($0))" } ?? ""
        var place = "in this folder"
        if let from = plan.sourceFolder, let folder, realPath(from) != realPath(folder.path) {
            place = "in another folder, \(from) (its relative paths are relative to that folder, not this one)"
        }
        var text =
            "The earlier part of this conversation ran in \(source)\(model) \(place). It is shown below as "
            + "\(source)'s own messages, with its tool calls and results labelled external_agent_tool_call / "
            + "external_agent_tool_result. Those tools belonged to \(source); your own tools are the ones available now."
        if plan.count(.condensed) + plan.count(.bare) > 0 {
            text += " Older turns are shortened: their tool calls are listed one line each, or left out."
        }
        if !plan.notCarriedKnown {
            text += " Earlier turns are not carried."
        } else if plan.notCarried > 0 {
            let span = [plan.notCarriedFrom, plan.notCarriedTo].compactMap { $0.map(day) }
            let when = span.count == 2 ? (span[0] == span[1] ? " from \(span[0])" : " from \(span[0]) to \(span[1])") : ""
            text += " \(plan.notCarried) earlier \(plan.notCarried == 1 ? "turn" : "turns")\(when) \(plan.notCarried == 1 ? "is" : "are") not carried."
        }
        if plan.unknown > 0 {
            text += " \(plan.unknown) \(plan.unknown == 1 ? "item" : "items") couldn't be carried."
        }
        return text
    }

    static let noteAllowance = String(repeating: " ", count: 800)

    public static func summary(_ text: String, from product: String) -> String {
        "Summary of the earlier conversation (written by \(product) when it compacted):\n\n" + text
    }

    public static func cut(_ text: String) -> String { cut(text, head: head, tail: tail) }

    public static func cut(_ text: String, to limit: Int) -> String {
        guard text.utf8.count > limit else { return text }
        return cut(text, head: limit * 2 / 3, tail: limit / 3)
    }

    static func cut(_ text: String, head: Int, tail: Int) -> String {
        guard text.count > head + tail + 200 else { return text }
        var start = text.index(text.startIndex, offsetBy: head)
        var end = text.index(text.endIndex, offsetBy: -tail)
        if let line = text[..<start].lastIndex(of: "\n"), text.distance(from: text.startIndex, to: line) > head / 2 { start = line }
        if let line = text[end...].firstIndex(of: "\n"), text.distance(from: line, to: text.endIndex) > tail / 2 {
            end = text.index(after: line)
        }
        let middle = text[start..<end]
        let lines = middle.count { $0 == "\n" }
        let marker = lines > 0 ? "[… \(lines) lines cut …]" : "[… \(middle.count) characters cut …]"
        return text[..<start].trimmingCharacters(in: .newlines) + "\n" + marker + "\n" + text[end...]
    }

    public static func oneLine(_ text: String, limit: Int = 160) -> String {
        let line = text.split(whereSeparator: \.isNewline).first.map(String.init) ?? text
        return line.count > limit ? String(line.prefix(limit)) + "…" : line
    }

    public static func requests(_ lines: [String]) -> String? {
        guard !lines.isEmpty else { return nil }
        return "Your earlier requests in this chat, oldest first (their turns aren't carried):\n"
            + lines.map { "- " + $0 }.joined(separator: "\n")
    }

    private static func day(_ date: Date) -> String {
        date.formatted(.iso8601.year().month().day())
    }
}
