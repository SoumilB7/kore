import Foundation
import HostClient
import LinkProtocol
import Testing

/// The jobs a test's link was asked, in turn.
@MainActor private final class Asked { var jobs: [JobWire.Job] = [] }

/// The box card as re-adding a box shows it: the first add goes straight through, an install
/// ends with a fresh look (or its one-line failure, a hang included), a newer CLI there isn't
/// something to fix, and the count is what Fix does.
@MainActor
@Suite(.serialized)
struct BoxCardTests {
    private func defaults() throws -> UserDefaults { try #require(UserDefaults(suiteName: "boxcard-\(UUID().uuidString)")) }
    private func machine(_ kind: FakeSSH.Kind) throws -> BoxMachine { try #require(BoxMachine.parse(kind.detection)) }

    /// This Mac as the owner's was: codex 0.170, gh 2.92, git 2.54, node 25.8, its own skills,
    /// MCP servers and default models.
    private func mac() throws -> BoxMachine {
        var mac = try machine(.macOS)
        mac.versions = [
            "claude": "2.1.322 (Claude Code)", "codex": "codex-cli 0.170.0", "gh": "gh version 2.92.0 (2026-04-01)", "git": "git version 2.54.0",
            "node": "v25.8.0",
        ]
        for tool in ["codex", "gh", "node"] { mac.tools[tool] = "/opt/homebrew/bin/" + tool }
        mac.gitName = "Me"
        mac.gitEmail = "me@example.com"
        var facts = AgentFacts()
        facts.claudeSkills = ["autoreview", "logging-best-practices", "pstack-claude-in-your-own-words"]
        facts.codexMCP = ["computer-use", "cua_repl", "node_repl"]
        facts.claudeModel = "opus[1m]"
        facts.codexModel = "gpt-6.1-sol"
        mac.facts = facts
        return mac
    }

    /// mybox as it was: codex 0.167 (older), gh 2.103 (newer), git 2.47, node 20.19.
    private func box(codex: String = "0.167.0") throws -> BoxMachine {
        var box = try machine(.linuxSystemd)
        box.versions = [
            "claude": "2.1.322 (Claude Code)", "codex": "codex-cli \(codex)", "gh": "gh version 2.103.0 (2026-10-01)", "git": "git version 2.47.3",
            "node": "v20.19.2",
        ]
        for tool in ["claude", "codex", "gh", "node", "npm"] { box.tools[tool] = "/home/me/.npm-global/bin/" + tool }
        box.facts = AgentFacts()
        return box
    }

    /// A detection script's answer for `box`, as the fake ssh prints it.
    private func detection(_ box: BoxMachine) -> String {
        FakeSSH.Kind.linuxSystemd.detection + "\n" + box.tools.map { "has.\($0.key)=\($0.value)" }.joined(separator: "\n") + "\n"
            + box.versions.map { "v.\($0.key)=\($0.value)" }.joined(separator: "\n") + "\nfacts={}\n"
    }

    // MARK: 1 · The first add

    /// The first link comes up and is turned away before its welcome (as a first add's tailnet
    /// try is, the box still holding this Mac's old key), and the link dials SSH again at once.
    /// The probe waits for that dial: the box is Ready, never "Can't reach mybox · Try again".
    @Test func theFirstAddGoesThroughWithNoRetry() async throws {
        let root = Fixture.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        @MainActor final class Dials {
            var count = 0
            weak var connection: HostConnection?
        }
        let dials = Dials()
        let fake = try FakeSSH()
        defer { fake.finish() }
        let list = BoxList(defaults: try defaults(), hosts: { [] }, cacheRoot: root.appendingPathComponent("cache"), connection: { alias in
            if let live = dials.connection { return live }
            let connection = HostConnection(alias: alias, cache: HostCache(alias: alias, root: root.appendingPathComponent("conn"))) {
                let (client, host) = FakeHost.pair()
                dials.count += 1
                let first = dials.count == 1
                Task { @MainActor in
                    if first {
                        // Turned away before the welcome, as the switch's own newer link: dialled again at once.
                        host.send(.challenge(nonce: "bm9uY2U="))
                        _ = await host.next("hello")
                        dials.connection?.ownRouteCameUp()
                        host.send(.bye(.replaced))
                        return
                    }
                    // The SSH dial after it: up a moment later, past the probe's next look.
                    try? await Task.sleep(for: .milliseconds(300))
                    _ = await host.handshake(windows: [], chats: [])
                    let ask = await host.next("cmd")
                    host.send(json: ["t": "result", "ok": true, "id": ask?["id"] ?? "", "folders": [["windowId": "w_1", "path": "/home/me/app"]]])
                }
                return client
            }
            dials.connection = connection
            return connection
        }) { alias, grant in BoxSetup(alias: alias, grant: grant, shell: fake.shell, binary: fake.binary()) }
        list.findMac = { nil }
        list.add("mybox")
        var known = try machine(.linuxSystemd)
        known.versions = [:]
        known.keep("mybox", root: root.appendingPathComponent("cache"))
        list.reload()
        await list.probe("mybox")
        #expect(dials.count == 2)
        #expect(list.box("mybox")?.status == .ready)
        #expect(list.box("mybox")?.note?.line != "Can't reach mybox")
        #expect(list.box("mybox")?.folders.map(\.path) == ["/home/me/app"])
    }

    // MARK: 2 · After an install

    @Test func theCardLooksAgainAfterAnInstall() async throws {
        let fake = try FakeSSH()
        defer { fake.finish() }
        let mac = try mac()
        let list = BoxList(defaults: try defaults(), hosts: { [] }, cacheRoot: fake.root, setup: { alias, grant in
            BoxSetup(alias: alias, grant: grant, shell: fake.shell, binary: fake.binary())
        })
        list.findMac = { mac }
        list.add("mybox")
        let detectionFile = fake.root.appendingPathComponent("detection")
        try Data(detection(try box()).utf8).write(to: detectionFile)
        await list.detect("mybox")
        // The logins as the card read them: claude on another account there.
        await list.compare("mybox", macLogins: ["claude": BoxLogin(signedIn: true, who: "a@b.c")], boxLogins: ["claude": BoxLogin(signedIn: true, who: "x@y.z")])
        #expect(list.box("mybox")?.parity?.differences.map(\.id) == ["version.codex", "login.claude"])

        // Its link is up now: the install and every look after it are asked over it, never SSH.
        let asked = Asked()
        list.netJobs = { _ in
            BoxList.NetJobs(caps: [JobWire.cap]) { ask in
                asked.jobs.append(ask.job)
                let said = ask.job == .detect ? ((try? String(contentsOf: detectionFile, encoding: .utf8)) ?? "") : "ok"
                return JobWire.Result(id: ask.id, status: 0, output: said)
            }
        }
        // The update lands (codex 0.171 there now): the look after it shows it, and the logins stay.
        try Data(detection(try box(codex: "0.171.0")).utf8).write(to: detectionFile)
        #expect(await list.install(.codex, on: "mybox") == nil)
        #expect(list.box("mybox")?.machine?.versions["codex"] == "codex-cli 0.171.0")
        #expect(list.box("mybox")?.parity?.differences.map(\.id) == ["login.claude"])
        #expect(list.box("mybox")?.parity?.notes.contains { $0.line == "codex 0.171 on mybox, 0.170 here" && $0.fix == nil } == true)
        #expect(fake.calls == ["ssh mybox sh -s: # kore: detect"] && asked.jobs == [.agent, .detect])

        // An install that ran but changed nothing says so, never "Installing…" or the old line alone.
        try Data(detection(try box()).utf8).write(to: detectionFile)
        await list.detect("mybox")
        #expect(await list.install(.codex, on: "mybox") == BoxSetup.Failure(message: "codex is still 0.167 on mybox", fix: nil))
    }

    // MARK: 3 · A newer box

    @Test func aNewerOrEqualBoxVersionIsNotADifference() throws {
        let mac = try mac()
        var box = try box()
        box.versions["codex"] = "codex-cli 0.170.2"
        let parity = BoxParity.compare(mac: mac, box: box, name: "mybox")
        #expect(!parity.differences.contains { $0.id == "version.gh" || $0.id == "version.codex" })
        // gh newer there: said, with nothing to press; codex the same: not said at all.
        #expect(parity.notes.first { $0.id == "version.gh" } == .init(id: "version.gh", line: "gh 2.103 on mybox, 2.92 here", fix: nil))
        #expect(!parity.notes.contains { $0.id == "version.codex" })
        #expect(BoxMachine.older("gh version 2.92.0", than: "gh version 2.103.0"))
        #expect(!BoxMachine.older("gh version 2.103.0", than: "gh version 2.92.0"))
        #expect(!BoxMachine.older("codex-cli 0.170.0", than: "codex-cli 0.170.0"))
        #expect(!BoxMachine.older("unknown", than: "codex-cli 0.170.0"))
    }

    // MARK: 4 · A download that hangs

    /// The script's own bound: curl's timeout comes back as one line the card shows.
    @Test func anInstallDownloadTimesOutWithOneLine() async throws {
        let root = Fixture.scratch()
        defer { try? FileManager.default.removeItem(at: root) }
        let bin = root.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        // A curl that times out (its exit 28), and the arguments it was given.
        let curl = bin.appendingPathComponent("curl")
        try "#!/bin/sh\necho \"$@\" >> '\(root.path)/curl.args'\nexit 28\n".write(to: curl, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: curl.path)
        var debian = try machine(.linuxSystemd)
        debian.tools["unzip"] = "/usr/bin/unzip"
        for agent in [BoxAgent.gh, .claude] {
            let script = try agent.install(on: debian, name: "mybox").get()
            let ran = await BoxShell.local("HOME='\(root.path)'; PATH='\(bin.path)':$PATH; export HOME PATH\n" + script)
            #expect(!ran.ok)
            let site = agent == .gh ? "api.github.com" : "claude.ai"
            #expect(ran.lastLine == "the download from \(site) timed out after \(BoxAgent.small) s")
        }
        let args = try String(contentsOf: root.appendingPathComponent("curl.args"), encoding: .utf8)
        #expect(args.split(separator: "\n").allSatisfy { $0.contains("--connect-timeout 20 --max-time \(BoxAgent.small)") })
        // Every download in every script is bounded.
        for agent in BoxAgent.allCases {
            for kind in [FakeSSH.Kind.linuxSystemd, .macOS] {
                var machine = try machine(kind)
                machine.tools["bash"] = "/bin/bash"
                machine.tools["tar"] = "/usr/bin/tar"
                guard case .success(let script) = agent.install(on: machine, name: "box") else { continue }
                #expect(!script.contains("curl -fsSL https"), "\(agent) on \(kind)")
                #expect(!script.contains("| tar"), "\(agent) on \(kind)")
            }
        }
    }

    /// No link up: an install, a tool and the git identity wait for it a moment and say so, and
    /// never run a script over SSH (the owner's rule: this Mac asks the box's kore-host).
    @Test func withNoLinkNothingIsInstalledOverSSH() async throws {
        let fake = try FakeSSH()
        defer { fake.finish() }
        try Data(detection(try box()).utf8).write(to: fake.root.appendingPathComponent("detection"))
        let list = BoxList(defaults: try defaults(), hosts: { [] }, cacheRoot: fake.root, setup: { alias, grant in
            BoxSetup(alias: alias, grant: grant, shell: fake.shell, binary: fake.binary())
        })
        let mac = try mac()
        list.findMac = { mac }
        list.linkWait = .milliseconds(50)
        list.netJobs = { _ in nil }
        list.add("mybox")
        await list.detect("mybox")
        let looked = fake.calls
        #expect(looked == ["ssh mybox sh -s: # kore: detect"])
        let down = [BoxList.linkDownLine("mybox"), BoxList.netOnlyLine("mybox")]
        #expect(down.contains(await list.install(.codex, on: "mybox")?.message ?? ""))
        #expect(down.contains(await list.installTool("rsync", on: "mybox")?.message ?? "") || list.box("mybox")?.machine?.toolScript("rsync") == nil)
        #expect(down.contains(await list.setGitIdentity(name: "a", email: "b@c", on: "mybox")?.message ?? ""))
        #expect(fake.calls == looked)
        // Linked, a kore-host that takes no jobs is updated first: one line, still no SSH.
        list.netJobs = { _ in BoxList.NetJobs(caps: []) { _ in nil } }
        #expect(await list.install(.codex, on: "mybox") == BoxList.needsUpdate("mybox"))
        #expect(await list.setGitIdentity(name: "a", email: "b@c", on: "mybox") == BoxList.needsUpdate("mybox"))
        #expect(fake.calls == looked)
    }

    /// SSH that connects and never answers, its output held open by a child (a ProxyCommand) that
    /// ignores the end: each action the person starts ends at its bound, with one plain line. Both
    /// never end by themselves, so an action that waited for either would hang (the time limit);
    /// no wall-clock bound, which a busy Mac broke (0.3.11 gate: 7 s at load ~100).
    @Test(.timeLimit(.minutes(1))) func deadSSHEndsEveryActionFastAndSaysSo() async throws {
        // Its own name: another test's live link to "mybox" would word it as connected.
        let alias = "dead-ssh-box"
        let fake = try FakeSSH()
        defer { fake.finish() }
        try Data(detection(try box()).utf8).write(to: fake.root.appendingPathComponent("detection"))
        let path = fake.root.appendingPathComponent("ssh")
        func ssh(_ body: String) throws {
            try ("#!/bin/sh\n" + body).write(to: path, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path.path)
        }
        // The healthy look under the usual limits (a busy Mac may take more than half a second to
        // answer it), the dead ones under half a second.
        final class Limits: @unchecked Sendable { var shell: BoxShell; init(_ shell: BoxShell) { self.shell = shell } }
        let limits = Limits(fake.shell)
        let list = BoxList(defaults: try defaults(), hosts: { [] }, cacheRoot: fake.root, setup: { alias, grant in
            BoxSetup(alias: alias, grant: grant, shell: limits.shell, binary: fake.binary())
        })
        let mac = try mac()
        list.findMac = { mac }
        list.add(alias)
        try ssh("cat > /dev/null; cat '\(fake.root.path)/detection'\n")
        _ = try await list.look(alias).get()
        limits.shell.quick = .milliseconds(500)
        limits.shell.reach = .milliseconds(500)
        // Each run's holder of the output: its pid, ended by the test alone (it outlives the time limit).
        let holders = fake.root.appendingPathComponent("holders")
        func held() -> [pid_t] {
            ((try? String(contentsOf: holders, encoding: .utf8)) ?? "").split(whereSeparator: \.isNewline).compactMap { pid_t($0) }
        }
        defer { for pid in held() { kill(pid, SIGKILL) } }
        try ssh("(trap '' TERM HUP; exec sleep 120) &\necho $! >> '\(holders.path)'\ntrap '' TERM\nexec sleep 120\n")
        let dead = BoxSetup.Failure(message: "Can't reach \(alias)", fix: .tryAgain)
        func bounded(_ what: String, _ action: () async -> Bool) async {
            let before = held().count
            #expect(await action(), "\(what)")
            // It ended while its output was still held open: by its bound, not the holder's end.
            let now = held()
            #expect(now.dropFirst(before).allSatisfy { kill($0, 0) == 0 }, "\(what) waited for its output to close")
        }
        func said(_ what: String, _ why: BoxSetup.Failure?) -> Bool {
            if why != dead { Issue.record("\(what): \(String(describing: why))") }
            return why == dead
        }
        await bounded("Check again") { said("Check again", { if case .failure(let why) = $0 { why } else { nil } }(await list.look(alias))) }
        // An install and the git identity never go over SSH: no link, they say so at its wait.
        list.linkWait = .milliseconds(50)
        let runs = held().count
        for why in [await list.install(.codex, on: alias), await list.setGitIdentity(name: "a", email: "b@c", on: alias)] {
            #expect([BoxList.linkDownLine(alias), BoxList.netOnlyLine(alias)].contains(why?.message ?? ""))
        }
        #expect(held().count == runs)
        await bounded("host key scan") { await BoxHostKey.scan(alias, shell: limits.shell) == nil }
    }

    // MARK: 6 · The count

    /// The owner's card: 9 lines counted; only the older codex is Fix's to change.
    @Test func theDifferenceCountIsWhatFixDoes() throws {
        let parity = BoxParity.compare(mac: try mac(), box: try box(), name: "mybox")
        #expect(parity.differences.map(\.line) == ["codex 0.167 on mybox, 0.170 here"])
        #expect(parity.differences.allSatisfy { BoxParity.counts($0.fix) })
        #expect(parity.notes.map(\.line) == [
            "gh 2.103 on mybox, 2.92 here", "git 2.47 on mybox, 2.54 here", "node 20.19 on mybox, 25.8 here",
            "claude skills not on mybox: autoreview, logging-best-practices, pstack-claude-in-your-own-words",
            "codex MCP not on mybox: computer-use, cua_repl, node_repl",
            "claude's default model is its own on mybox, opus[1m] here", "codex's default model is its own on mybox, gpt-6.1-sol here",
        ])
        #expect(parity.notes.allSatisfy { !BoxParity.counts($0.fix) })
        var row = BoxList.Box(alias: "mybox")
        row.status = .ready
        row.folders = [BoxFolder(path: "/srv")]
        row.machine = try box()
        row.parity = parity
        #expect(row.note == .init(line: "1 difference from this Mac", action: .differences(1)))
        // Nothing for Fix to do: no Fix at all, the notes stay in the card.
        row.parity = BoxParity.compare(mac: try mac(), box: try box(codex: "0.171.0"), name: "mybox")
        #expect(row.parity?.differences.isEmpty == true)
        #expect(row.note == nil)
        // A tool that needs sudo is a Copy for the user: said, not counted.
        #expect(!BoxParity.counts(.copy("sudo apt-get install rsync")))
        #expect(BoxParity.counts(.tool("rsync")) && BoxParity.counts(.signIn(.codex)) && BoxParity.counts(.install(.gh)))
    }
}
