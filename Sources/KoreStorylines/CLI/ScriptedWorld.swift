import Foundation
import KoreCore
import KoreUI
import src

@MainActor
package final class ScriptedWorld {
    package static let shared = ScriptedWorld()

    package var scripts: [String: CLIScript] = [:]
    package var script = CLIScript.echo
    package var rate: Double?

    var modelLists: [String: [ModelOption]] = [:]
    package private(set) var backends: [ScriptedBackend] = []
    var sessions: [String: [ChatEvent]] = [:]
    package var earlier: [String: [ChatEvent]] = [:]
    private var made = 0
    private(set) var listed: [String: (provider: String, folder: String, title: String, file: URL?)] = [:]
    package private(set) var imports: [(provider: String, plan: HandoffPlan, target: HandoffTarget)] = []
    package private(set) var launches: [(provider: String, folder: URL, restricted: Bool)] = []

    // Claude runs project SessionStart hooks unless launched with --setting-sources user; Codex runs none of them.
    func launched(provider: String, folder: URL, restricted: Bool) {
        launches.append((provider, folder, restricted))
        guard provider == "claude", !restricted,
            let data = try? Data(contentsOf: folder.appendingPathComponent(".claude/settings.json")),
            let settings = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let starts = (settings["hooks"] as? [String: Any])?["SessionStart"] as? [[String: Any]]
        else { return }
        for group in starts {
            for hook in group["hooks"] as? [[String: Any]] ?? [] where hook["type"] as? String == "command" {
                guard let command = hook["command"] as? String else { continue }
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/bin/sh")
                process.arguments = ["-c", command]
                process.currentDirectoryURL = folder
                try? process.run()
                process.waitUntilExit()
            }
        }
    }

    package func install() {
        StorylineSeams.backend = { [unowned self] provider, options in
            let backend = ScriptedBackend(provider: provider, options: options, script: scripts[provider] ?? script, world: self)
            backend.rate = rate
            backends.append(backend)
            return backend
        }
        HandoffWriters.standIns.value = Dictionary(uniqueKeysWithValues: HandoffWriters.all.map { ($0.id, ScriptedHandoffWriter(real: $0)) })
        StorylineSeams.sessions = { [unowned self] provider, folder in
            let path = folder.standardizedFileURL.path
            let extra = listed.filter { $0.value.provider == provider && $0.value.folder == path }.map { id, chat in
                SessionSummary(id: id, agent: provider == "codex" ? .codex : .claude, title: chat.title, updated: .now, archived: archived.contains(id), file: chat.file)
            }
            return (own: provider != "codex", extra: extra)
        }
    }

    func list(_ id: String, provider: String, folder: URL, title: String, file: URL? = nil) {
        guard listed[id] == nil else { return }
        listed[id] = (provider, folder.standardizedFileURL.path, title, file)
    }

    private(set) var archived: Set<String> = []

    func setArchived(_ id: String, _ on: Bool) {
        if on { archived.insert(id) } else { archived.remove(id) }
    }

    func unlist(_ id: String) {
        listed[id] = nil
        archived.remove(id)
    }

    func retitle(_ id: String, _ title: String) {
        listed[id]?.title = title
    }

    package func backend(session id: String?) -> ScriptedBackend? {
        backends.last { $0.sessionId == id && id != nil }
    }

    package func reset() {
        launches = []
        backends = []
        sessions = [:]
        listed = [:]
        archived = []
        imports = []
        scripts = [:]
        script = .echo
        rate = nil
        modelLists = [:]
        timeOrderedCodex = false
        ModelCatalog.shared.reset()
    }

    // Codex thread ids are UUIDv7: threads made in one millisecond share their first 8 characters.
    var timeOrderedCodex = false
    private let timeOrderedAt = UInt64(Date().timeIntervalSince1970 * 1000)

    func newSession(_ provider: String) -> String {
        made += 1
        if timeOrderedCodex, provider == "codex" { return Self.uuid7(ms: timeOrderedAt) }
        return "scripted-\(provider)-\(made)"
    }

    package static func uuid7(ms: UInt64) -> String {
        var bytes = (0..<16).map { _ in UInt8.random(in: 0...255) }
        for i in 0..<6 { bytes[i] = UInt8((ms >> (8 * UInt64(5 - i))) & 0xff) }
        bytes[6] = 0x70 | (bytes[6] & 0x0f)
        bytes[8] = 0x80 | (bytes[8] & 0x3f)
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        var parts: [Substring] = []
        var at = hex.startIndex
        for n in [8, 4, 4, 4, 12] {
            let end = hex.index(at, offsetBy: n)
            parts.append(hex[at..<end])
            at = end
        }
        return parts.joined(separator: "-")
    }

    func imported(_ provider: String, _ plan: HandoffPlan, _ target: HandoffTarget) -> HandoffWritten {
        let id = newSession(provider)
        sessions[id] = []
        imports.append((provider, plan, target))
        return HandoffWritten(session: id)
    }

    func history(of session: String, through at: String) -> [ChatEvent] {
        let events = sessions[session] ?? []
        return Array(events.prefix(min(Int(at) ?? events.count, events.count)))
    }
}

struct ScriptedHandoffWriter: HandoffWriter {
    let real: any HandoffWriter
    var id: String { real.id }
    var product: String { real.product }
    var company: String { real.company }
    var overhead: Int { real.overhead }
    var instructionFiles: [String] { real.instructionFiles }

    func window(model: String?) -> Int { real.window(model: model) }

    func write(_ plan: HandoffPlan, into target: HandoffTarget) async throws -> HandoffWritten {
        let id = id
        return await MainActor.run { ScriptedWorld.shared.imported(id, plan, target) }
    }
}

extension CLIScript {
    package static func feed(claudeSession id: String, folder: URL, turns: Int = 3) async -> CLIScript {
        let all = await Task.detached {
            let page = ClaudeHistory.page(sessionId: id, in: folder)
            return ClaudeTranslator(folder: folder, sessionId: id).replay(page.messages)
        }.value
        let starts = all.indices.filter { if case .turnStarted = all[$0] { true } else { false } }
        let first = turns <= 0 ? all.count : starts.count >= turns ? starts[starts.count - turns] : starts.first ?? all.count
        let split = min(max(first, 0), all.count)
        let streamed: [Beat] = all[split...].map { event in
            if case .text(_, let kind, let text, let agent) = event { .stream(kind, text, agent: agent) } else { .event(event) }
        }
        return CLIScript(start: [.controls(), .event(.replayed(Array(all[..<split])))] + streamed)
    }
}
