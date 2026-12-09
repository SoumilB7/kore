import Foundation

public enum HandoffSource: Sendable, Hashable {
    case file(URL)
    case session(provider: String, id: String)
}

public struct HandoffPreview: Sendable, Equatable {
    public let file: URL
    public let format: String
    public let product: String
    public let sessionId: String
    public let title: String
    public let turns: Int?
    public let full: Int
    public let condensed: Int
    public let bare: Int
    public let notCarried: Int
    public let summary: Bool
    public let tokens: Int
    public let budget: Int
    public let from: Date?
    public let to: Date?
    public let notCarriedFrom: Date?
    public let notCarriedTo: Date?
    public let model: String?
    public let mode: String?
    public let effort: String?

    public var carried: Int { full + condensed + bare }

    package init(_ segment: HandoffSegment, _ plan: HandoffPlan, file: URL) {
        self.file = file
        format = segment.source
        product = segment.product
        sessionId = segment.sessionId
        title = segment.shownTitle
        turns = segment.earlier.map { segment.turns.count + $0 }
        full = plan.count(.full)
        condensed = plan.count(.condensed)
        bare = plan.count(.bare)
        notCarried = plan.notCarried
        summary = plan.summary != nil
        tokens = plan.tokens
        budget = plan.budget
        from = segment.turns.first?.at
        to = segment.turns.last?.at
        notCarriedFrom = plan.notCarriedFrom
        notCarriedTo = plan.notCarriedTo
        model = segment.model
        mode = segment.mode
        effort = segment.effort
    }
}

public enum HandoffImport {
    public static func plan(_ file: URL, for writer: any HandoffWriter, model: String?, window: Int? = nil)
        -> (segment: HandoffSegment, plan: HandoffPlan)?
    {
        let window = window ?? writer.window(model: model)
        guard let segment = HandoffFormats.read(file, window: window).map(HandoffRecords.chained) else { return nil }
        let plan = HandoffBudget.plan(segment, window: window)
        return plan.isEmpty ? nil : (segment, plan)
    }

    public static func preview(_ file: URL, for writer: any HandoffWriter, model: String?, window: Int? = nil) -> HandoffPreview? {
        try? inspect(file, for: writer, model: model, window: window).get()
    }

    public static func inspect(_ file: URL, for writer: any HandoffWriter, model: String?, window: Int? = nil)
        -> Result<HandoffPreview, HandoffReadError>
    {
        let window = window ?? writer.window(model: model)
        return HandoffFormats.check(file, window: window).map(HandoffRecords.chained).map { segment in
            HandoffPreview(segment, HandoffBudget.plan(segment, window: window), file: file)
        }
    }

    public static func write(
        _ segment: HandoffSegment, _ plan: HandoffPlan, file: URL, into target: HandoffTarget, writer: any HandoffWriter
    ) async throws -> HandoffRecord {
        let written = try await writer.write(plan, into: target)
        let record = HandoffRecord(
            source: .init(cli: segment.source, session: segment.sessionId), sourceFile: file, sourceProduct: segment.product,
            cutoff: plan.cutoff, sourceTitle: segment.shownTitle, sourceModel: segment.model,
            target: .init(cli: writer.id, session: written.session), targetModel: target.model, folder: target.folder,
            carried: .init(plan), written: written.rows, instructions: target.instructions?.path)
        let history = plan.entries.map { entry in
            var turn = entry.turn
            turn.carriedAs = entry.level
            return turn
        }
        try await Task.detached { try HandoffRecords.save(record, history: history, summary: plan.summary) }.value
        return record
    }
}
