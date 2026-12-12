import Foundation
import KoreCore
import LinkProtocol

extension BoxAgent {
    package func install(on machine: BoxMachine, name: String) -> Result<String, BoxSetup.Failure> {
        switch script(on: machine) {
        case .success(let script):
            return .success(script)
        case .failure(.tool(let tool)):
            let command = machine.installCommand(tool)
            return .failure(BoxSetup.Failure(
                message: "\(tool) isn't on \(name) · \(rawValue)'s install needs it",
                fix: command.map { machine.installsWithoutPassword(tool) ? .install(tool) : .copy($0) }))
        case .failure(.noBuild):
            return .failure(BoxSetup.Failure(message: "\(rawValue) has no build for \(machine.kind)"))
        }
    }
}

package struct BoxLogin: Equatable, Sendable {
    package var signedIn: Bool
    package var who: String?

    package init(signedIn: Bool, who: String? = nil) {
        self.signedIn = signedIn
        self.who = who
    }

    package static func said(_ line: BoxAccounts.Line) -> BoxLogin? {
        guard let on = line.signedIn else { return nil }
        let who = line.said.flatMap { said -> String? in
            guard let range = said.range(of: "Signed in as ") else { return nil }
            let rest = said[range.upperBound...].trimmingCharacters(in: CharacterSet(charactersIn: ". "))
            return rest.isEmpty ? nil : rest
        }
        return BoxLogin(signedIn: on, who: who)
    }
}

// Never copy the Mac's MCP server entries to a box: an entry can carry a secret.
package struct BoxParity: Equatable, Sendable {
    package enum Fix: Equatable, Sendable {
        case install(BoxAgent)
        case signIn(BoxAgent)
        case gitIdentity(name: String?, email: String?)
        case tool(String)
        case copy(String)
    }

    package struct Difference: Equatable, Sendable, Identifiable {
        package var id: String
        package var line: String
        package var fix: Fix?

        package init(id: String, line: String, fix: Fix? = nil) {
            self.id = id
            self.line = line
            self.fix = fix
        }
    }

    package var differences: [Difference] = []
    package var notes: [Difference] = []

    package init(differences: [Difference] = [], notes: [Difference] = []) {
        self.differences = differences
        self.notes = notes
    }

    package var isEmpty: Bool { differences.isEmpty }

    package static func counts(_ fix: Fix?) -> Bool {
        switch fix {
        case .install?, .signIn?, .gitIdentity?, .tool?: true
        case .copy?, nil: false
        }
    }

    package static func compare(
        mac: BoxMachine, box: BoxMachine, name: String, macLogins: [String: BoxLogin] = [:], boxLogins: [String: BoxLogin] = [:]
    ) -> BoxParity {
        var out: [Difference] = []
        var notes: [Difference] = []
        func add(_ id: String, _ line: String, _ fix: Fix? = nil) {
            let difference = Difference(id: id, line: line, fix: fix)
            if counts(fix) { out.append(difference) } else { notes.append(difference) }
        }

        for tool in BoxMachine.compared {
            let here = mac.versions[tool] ?? mac.tools[tool]
            guard here != nil else { continue }
            let agent = BoxAgent(rawValue: tool)
            guard box.has(tool) || box.versions[tool] != nil else {
                let fix: Fix? =
                    agent.map { .install($0) }
                    ?? box.installCommand(tool).map { box.installsWithoutPassword(tool) ? .tool(tool) : .copy($0) }
                add("tool." + tool, "\(tool) isn't on \(name)", fix)
                continue
            }
            guard tool != "rsync", let macLine = mac.versions[tool], let boxLine = box.versions[tool],
                let mine = BoxMachine.majorMinor(macLine), let theirs = BoxMachine.majorMinor(boxLine), mine != theirs
            else { continue }
            let older = BoxMachine.older(boxLine, than: macLine)
            add("version." + tool, "\(tool) \(theirs) on \(name), \(mine) here", older ? agent.map { .install($0) } : nil)
        }

        for agent in BoxAgent.allCases {
            guard let mine = macLogins[agent.account], mine.signedIn, box.has(agent.rawValue) || box.versions[agent.rawValue] != nil,
                let theirs = boxLogins[agent.account]
            else { continue }
            if !theirs.signedIn {
                add("login." + agent.rawValue, "\(agent.rawValue) isn't signed in on \(name)", .signIn(agent))
            } else if let a = mine.who, let b = theirs.who, a.lowercased() != b.lowercased() {
                add("login." + agent.rawValue, "\(agent.rawValue) is \(b) on \(name), \(a) here", .signIn(agent))
            }
        }

        if mac.gitName != nil || mac.gitEmail != nil, box.has("git"), mac.gitName != box.gitName || mac.gitEmail != box.gitEmail {
            let who = [mac.gitName, mac.gitEmail.map { "<\($0)>" }].compactMap { $0 }.joined(separator: " ")
            let line = box.gitName == nil && box.gitEmail == nil ? "git on \(name) has no name · \(who) here" : "git on \(name) commits as someone else · \(who) here"
            add("git.identity", line, .gitIdentity(name: mac.gitName, email: mac.gitEmail))
        }

        if let mine = mac.facts, let theirs = box.facts {
            func lacking(_ id: String, _ what: String, _ a: [String], _ b: [String]) {
                let gone = a.filter { !b.contains($0) }
                guard !gone.isEmpty else { return }
                let shown = gone.prefix(3).joined(separator: ", ") + (gone.count > 3 ? " +\(gone.count - 3)" : "")
                add(id, "\(what) not on \(name): \(shown)")
            }
            lacking("claude.mcp", "claude MCP", mine.claudeMCP, theirs.claudeMCP)
            lacking("claude.skills", "claude skills", mine.claudeSkills, theirs.claudeSkills)
            lacking("claude.plugins", "claude plugins", mine.claudePlugins, theirs.claudePlugins)
            lacking("claude.agents", "claude agents", mine.claudeAgents, theirs.claudeAgents)
            lacking("codex.mcp", "codex MCP", mine.codexMCP, theirs.codexMCP)
            for (cli, a, b) in [("claude", mine.claudeModel, theirs.claudeModel), ("codex", mine.codexModel, theirs.codexModel)] {
                guard let a, a != b else { continue }
                add(cli + ".model", "\(cli)'s default model is \(b ?? "its own") on \(name), \(a) here")
            }
        }
        return BoxParity(differences: out, notes: notes)
    }

    package static func gitScript(name: String?, email: String?) -> String { BoxMachine.gitScript(name: name, email: email) }
}

package enum MacMachine {
    package static func find() async -> BoxMachine? {
        let ran = await BoxShell.local(BoxMachine.script(deep: true))
        var machine = BoxMachine.parse(ran.output)
        machine?.facts = AgentFacts.read(home: FileManager.default.homeDirectoryForCurrentUser)
        return machine
    }
}

extension BoxShell {
    package static func local(_ script: String) async -> BoxRan {
        await BoxShell(ssh: "/bin/sh").process(["-s"], input: script)
    }
}
