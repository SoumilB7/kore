import Foundation

// Codex reasoning/compaction items need encrypted content; a forged one fails the thread's next turn.
public struct CodexHandoffWriter: HandoffWriter {
    public let id = "codex"
    public let product = "Codex"
    public let company = "OpenAI"
    public let overhead = 23_000
    public let instructionFiles = ["AGENTS.md"]

    public init() {}

    public func window(model: String?) -> Int { HandoffBudget.codexWindow(model: model) }

    public func write(_ plan: HandoffPlan, into target: HandoffTarget) async throws -> HandoffWritten {
        var options = CodexSession.Options(
            cwd: target.folder, model: target.model, effort: target.effort,
            permissions: CodexSession.Permissions(rawValue: target.mode) ?? .askForApproval, plan: target.planMode,
            developerInstructions: target.instructions.flatMap(HandoffWriters.instructionText))
        options.untrusted = target.untrusted
        return HandoffWritten(session: try await Self.open(plan, options: options, title: target.title))
    }

    public static func items(_ plan: HandoffPlan, folder: URL? = nil) -> [JSONValue] {
        var items: [JSONValue] = [message("developer", [text(HandoffRender.note(plan, folder: folder), output: false)])]
        if let summary = plan.summary {
            items.append(message("user", [text(HandoffRender.summary(summary, from: plan.product), output: false)]))
        }
        if let requests = HandoffRender.requests(plan.earlierRequests ?? []) {
            items.append(message("user", [text(requests, output: false)]))
        }
        for entry in plan.entries {
            let turn = HandoffRender.turn(entry.turn, entry.level)
            let images: [JSONValue] = turn.images.map { ["type": "input_image", "image_url": .string($0.dataURL)] }
            items.append(message("user", [text(turn.user, output: false)] + images))
            for block in turn.assistant { items.append(message("assistant", [text(block, output: true)])) }
        }
        return items
    }

    // A Codex thread has one writer at a time: close this app-server before a chat resumes the thread.
    static func open(_ plan: HandoffPlan, options: CodexSession.Options, title: String) async throws -> String {
        let session = try await CodexSession.start(options)
        do {
            let thread = await session.threadId
            try await session.rename(title)
            try await session.inject(items(plan, folder: options.cwd))
            await session.close()
            return thread
        } catch {
            await session.close()
            throw error
        }
    }

    private static func message(_ role: String, _ content: [JSONValue]) -> JSONValue {
        ["type": "message", "role": .string(role), "content": .array(content)]
    }

    private static func text(_ text: String, output: Bool) -> JSONValue {
        ["type": output ? "output_text" : "input_text", "text": .string(text)]
    }
}
