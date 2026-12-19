import Foundation
import KoreCore

extension ProviderDescriptor {
    package static let claude = ProviderDescriptor(
        id: "claude", name: "Claude", logoSVG: Logos.claude, logoIsTemplate: false,
        modes: ClaudeModes.all, planToggle: nil, historyAgent: .claude,
        availableModes: { model in
            ClaudeModes.all.filter { $0.listed && ($0.id != "auto" || model?.supportsAutoMode != false) }
        },
        nextMode: { mode, _, available in
            let auto = available.contains { $0.id == "auto" }
            let next =
                switch mode {
                case "default": "acceptEdits"
                case "acceptEdits": "plan"
                case "plan": auto ? "auto" : "default"
                default: "default"
                }
            return .mode(next)
        },
        makeBackend: { ClaudeBackend($0) },
        sessions: { folder in
            let hidden = ClaudeArchive.ids
            return ClaudeHistory.sessions(in: folder).map { session in
                var session = session
                session.archived = hidden.contains(session.id)
                return session
            }
        },
        setArchived: { id, archived, _ in
            ClaudeArchive.set(id, archived: archived)
            return true
        },
        historyFile: { id, folder in
            let file = ClaudeHistory.transcript(sessionId: id, in: folder)
            return FileManager.default.fileExists(atPath: file.path) ? file : nil
        },
        usage: UsageWording(product: "Claude Code", rows: ["Session (5hr)", "Weekly (7 day)"], resetsCaption: nil,
            fastCost: FastCost(times: "2×", detail: "Fast mode: 2× the price per token, paid from usage credits"),
            limitReset: URL(string: "https://claude.ai/settings/usage")),
        account: .claude,
        install: InstallWording(maker: "Anthropic", source: "claude.ai · into ~/.local/bin · about a minute · no Node needed"),
        fastMode: true,
        commands: [
            SlashCommand(
                name: "compact", description: "Free up context by summarizing the conversation so far",
                hint: "<optional custom summarization instructions>", kind: .command),
            SlashCommand(name: "context", description: "Show current context usage", hint: "", kind: .command),
            SlashCommand(name: "init", description: "Initialize a new CLAUDE.md file with codebase documentation", hint: "", kind: .command),
            .rename,
            SlashCommand(
                name: "security-review", description: "Complete a security review of the pending changes on the current branch", hint: "",
                kind: .command),
        ],
        pastPage: PastPage.claude,
        sessionFiles: { session, folder in
            SessionDelete.claudeFiles(session.id, transcript: session.file ?? ClaudeHistory.transcript(sessionId: session.id, in: folder))
        },
        deleteSession: { session, folder in
            let files = SessionDelete.claudeFiles(session.id, transcript: session.file ?? ClaudeHistory.transcript(sessionId: session.id, in: folder))
            guard SessionDelete.remove(files) else { return "Its files couldn't all be removed." }
            ClaudeArchive.set(session.id, archived: false)
            return nil
        })
}

package enum ClaudeModes {
    package static let all: [ModeOption] = [
        ModeOption(id: "default", label: "Manual", icon: ModeIcons.manual, rung: nil),
        ModeOption(id: "acceptEdits", label: "Edit automatically", icon: ModeIcons.editAutomatically, rung: .edits),
        ModeOption(id: "plan", label: "Plan", icon: ModeIcons.plan, rung: .plan),
        ModeOption(id: "auto", label: "Auto", icon: ModeIcons.auto, rung: .auto),
        ModeOption(id: fullAccess, label: "Full access", icon: ModeIcons.fullAccess, rung: .danger, iconSize: 15),
        ModeOption(id: "dontAsk", label: "Don't ask", icon: ModeIcons.manual, rung: .danger, listed: false),
    ]

    package static let fullAccess = "bypassPermissions"
}

package enum ClaudeArchive {
    private static let key = "archivedClaudeSessions"

    package static var ids: Set<String> { Set(UserDefaults.standard.stringArray(forKey: key) ?? []) }

    package static func set(_ id: String, archived: Bool) {
        var ids = ids
        if archived { ids.insert(id) } else { ids.remove(id) }
        UserDefaults.standard.set(ids.sorted(), forKey: key)
    }
}
