import Foundation
import KoreCore

@MainActor
package final class ImportedHistory {
    package let record: HandoffRecord
    private var turns: [HandoffTurn]?
    package private(set) var summary: String?

    package init(record: HandoffRecord, turns: [HandoffTurn]? = nil) {
        self.record = record
        self.turns = turns
    }

    package static func of(session id: String) -> ImportedHistory? {
        HandoffRecords.record(target: id).map { ImportedHistory(record: $0) }
    }

    package func events() async -> [ChatEvent] {
        if turns == nil {
            let session = record.target.session
            turns = await Task.detached { HandoffRecords.history(target: session) }.value ?? []
            if record.carried.summary { summary = await Task.detached { HandoffRecords.summary(target: session) }.value }
        }
        let turns = turns ?? []
        return await Task.detached { ImportedEvents.events(turns) }.value
    }

    package var estimate: ContextUsage {
        let overhead = HandoffWriters.writer(record.target.cli)?.overhead ?? 0
        let window = Int((Double(record.carried.budget) / HandoffBudget.share).rounded())
        var usage = ContextUsage(used: record.carried.tokens + overhead, window: window, autoCompacts: nil, at: record.at)
        usage.approximate = true
        return usage
    }

    package func divider(product: String) -> String {
        (["Continued in \(product)", record.targetModel, Self.day.string(from: record.at)].compactMap { $0 }).joined(separator: " · ")
    }

    package func cutMark(product: String) -> (text: String, help: String)? {
        let carried = record.carried
        guard carried.notCarried > 0 || carried.notCarriedKnown == false else { return nil }
        let text =
            carried.notCarriedKnown == false
            ? "Earlier turns not carried"
            : "\(carried.notCarried) earlier \(carried.notCarried == 1 ? "turn" : "turns") not carried"
                + Self.span(carried.notCarriedFrom, carried.notCarriedTo)
        var parts = ["Carried to \(product) from here"]
        if carried.summary { parts.append("with the summary below") }
        if carried.condensed > 0 { parts.append("\(carried.condensed) condensed") }
        if carried.bare > 0 { parts.append("\(carried.bare) as prompt and reply") }
        return (text, parts.joined(separator: " · "))
    }

    private static let day: DateFormatter = {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("d MMM")
        return f
    }()
}

enum ImportedEvents {
    package static func events(_ turns: [HandoffTurn]) -> [ChatEvent] {
        var events: [ChatEvent] = []
        var level: HandoffPlan.Level?
        for (index, turn) in turns.enumerated() {
            let id = "import-\(index)"
            if turn.carriedAs != level {
                level = turn.carriedAs
                switch level {
                case .condensed: events.append(.notice("Carried shortened from here: steps one line each", isError: false))
                case .bare: events.append(.notice("Carried as prompt and reply only from here", isError: false))
                case .full: if index > 0 { events.append(.notice("Carried in full from here", isError: false)) }
                case nil: break
                }
            }
            events.append(.turnStarted(id, origin: .user, at: turn.at ?? .distantPast))
            let prompt = ([turn.prompt] + turn.files).filter { !$0.isEmpty }
            let images = turn.images.map { image in
                SentAttachment(name: "Image", kind: .image, url: nil, image: Data(base64Encoded: image.data))
            }
            events.append(.userMessage(text: prompt.joined(separator: "\n"), attachments: images))
            for (number, step) in turn.steps.enumerated() {
                let call = "\(id)-\(number)"
                if step.kind == .text {
                    events.append(.text(call, .answer, step.output))
                    continue
                }
                events.append(
                    .toolStarted(
                        ToolCall(
                            id: call, name: step.tool, detail: HandoffRender.oneLine(step.title), input: step.detail,
                            readOnly: step.kind == .read || step.kind == .search)))
                switch step.status {
                case .interrupted: events.append(.toolStopped(id: call))
                case .ok, .error:
                    events.append(.toolFinished(id: call, output: step.output.isEmpty ? nil : step.output, isError: step.status == .error))
                }
            }
            if !turn.reply.isEmpty {
                events.append(.finalAnswer("\(id)-reply"))
                events.append(.text("\(id)-reply", .answer, turn.reply))
            }
            let outcome: TurnOutcome =
                switch turn.end {
                case .done: .completed
                case .interrupted: .interrupted
                case .failed(let reason): .failed(reason)
                }
            events.append(.turnFinished(id, outcome, duration: nil))
        }
        return events
    }
}

extension ImportedHistory {
    package static func span(_ from: Date?, _ to: Date?) -> String {
        guard let from, let to else { return "" }
        let day = DateFormatter()
        day.setLocalizedDateFormatFromTemplate("d MMM")
        let first = day.string(from: from), last = day.string(from: to)
        return first == last ? " (\(first))" : " (\(first)–\(last))"
    }
}
