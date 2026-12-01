import Foundation
import KoreCore
import LinkProtocol
import Testing

@testable import HostClient

/// The owner, 0.3.10: once a box is linked on KoreNet, everything goes over KoreNet; SSH is for
/// first setup, or a fallback while the link is down. Its machine look, agent and tool installs
/// and git identity go over the link (`host.job`); a host key's Trust and Set up never show while
/// it's linked. mybox's SSH is dead here (a stale tunnel): any SSH call fails the test.
@MainActor
@Suite(.serialized)
struct BoxJobsOverNetTests {
    /// What the box's link was asked, and how it answers each job.
    @MainActor final class FakeJobs {
        var asks: [JobWire.Ask] = []
        var answer: (JobWire.Ask) -> JobWire.Result? = { JobWire.Result(id: $0.id, status: 0, output: "") }
        var caps = [JobWire.cap]
        var up = true

        func jobs() -> BoxList.NetJobs {
            BoxList.NetJobs(caps: caps) { [self] ask in
                asks.append(ask)
                return answer(ask)
            }
        }
    }

    /// What a Linux box's look prints (`BoxMachine.script`), with `more` lines added.
    static func detected(_ more: [String] = []) -> String {
        (["uname=Linux x86_64", "uid=0", "home=/home/me", "hostname=mybox", "os.ID=ubuntu", "has.curl=/usr/bin/curl", "has.bash=/bin/bash",
          "has.tar=/usr/bin/tar", "has.git=/usr/bin/git", "has.apt-get=/usr/bin/apt-get", "has.npm=/usr/bin/npm"] + more).joined(separator: "\n") + "\n"
    }

    private func deadSSH() throws -> FakeSSH { try FakeSSH(status: 255, said: "ssh: connect to host 100.91.66.71 port 22: Operation timed out") }

    /// A list whose SSH is dead, its box linked on KoreNet with `jobs` (nil: not linked there).
    private func list(_ fake: FakeSSH, jobs: FakeJobs?) throws -> BoxList {
        let defaults = try #require(UserDefaults(suiteName: "boxjobs-\(UUID().uuidString)"))
        let list = BoxList(defaults: defaults, hosts: { [] }, cacheRoot: fake.root.appendingPathComponent("cache"), connection: { alias in
            HostConnection(alias: alias, cache: HostCache(alias: alias, root: fake.root.appendingPathComponent("conn"))) { FakeHost.pair().client }
        }) { alias, grant in BoxSetup(alias: alias, grant: grant, shell: fake.shell, binary: fake.binary()) }
        list.findMac = { nil }
        list.netJobs = { _ in jobs?.jobs() }
        list.onNet = { _ in jobs != nil }
        list.patience = .milliseconds(200)
        list.add("mybox")
        return list
    }

    @Test func theMachineIsFoundOverKoreNet() async throws {
        let fake = try deadSSH()
        defer { fake.finish() }
        let jobs = FakeJobs()
        jobs.answer = { JobWire.Result(id: $0.id, status: 0, output: Self.detected(["v.claude=2.1.0 (Claude Code)"])) }
        let list = try list(fake, jobs: jobs)
        let found = try await list.look("mybox").get()
        #expect(found.hostname == "mybox" && found.platform == "linux-x86_64" && found.versions["claude"] == "2.1.0 (Claude Code)")
        #expect(jobs.asks.map(\.job) == [.detect] && jobs.asks.first?.deep == true)
        #expect(list.box("mybox")?.machine == found)
        #expect(fake.calls.isEmpty, "\(fake.calls)")
    }

    /// A probe on KoreNet never looks over SSH beside the link: the link looks once it's up.
    @Test func aProbeOnKoreNetLooksOverTheLinkNotSSH() async throws {
        let fake = try deadSSH()
        defer { fake.finish() }
        let jobs = FakeJobs()
        jobs.answer = { JobWire.Result(id: $0.id, status: 0, output: Self.detected()) }
        let list = try list(fake, jobs: jobs)
        await list.probe("mybox")
        #expect(await until { list.box("mybox")?.machine != nil })
        #expect(jobs.asks.map(\.job) == [.detect])
        #expect(fake.calls.isEmpty, "\(fake.calls)")
    }

    /// claude and codex alike: the box builds the install from what it has, never this Mac's
    /// script over SSH; then it's looked at again, over the link too.
    @Test(arguments: [BoxAgent.claude, .codex])
    func anAgentInstallsOverKoreNet(_ agent: BoxAgent) async throws {
        let fake = try deadSSH()
        defer { fake.finish() }
        let jobs = FakeJobs()
        var installed = false
        jobs.answer = { ask in
            switch ask.job {
            case .agent:
                installed = true
                return JobWire.Result(id: ask.id, status: 0, output: "installed")
            default:
                return JobWire.Result(id: ask.id, status: 0, output: Self.detected(installed ? ["has.\(agent.rawValue)=/home/me/.local/bin/\(agent.rawValue)"] : []))
            }
        }
        let list = try list(fake, jobs: jobs)
        _ = try await list.look("mybox").get()
        let failed = await list.install(agent, on: "mybox")
        #expect(failed == nil, "\(failed?.message ?? "")")
        #expect(jobs.asks.map(\.job) == [.detect, .agent, .detect])
        #expect(jobs.asks[1].name == agent.rawValue)
        #expect(list.box("mybox")?.machine?.has(agent.rawValue) == true)
        #expect(fake.calls.isEmpty, "\(fake.calls)")
    }

    /// The box's own words when its install fails; a box whose kore-host takes no jobs needs an
    /// update (over KoreNet too), and SSH isn't tried either way.
    @Test(arguments: [BoxAgent.claude, .codex])
    func aFailedOrUnsupportedInstallOverKoreNetSaysWhy(_ agent: BoxAgent) async throws {
        let fake = try deadSSH()
        defer { fake.finish() }
        let jobs = FakeJobs()
        jobs.answer = { ask in
            ask.job == .agent
                ? JobWire.Result(id: ask.id, status: 1, output: "the download from claude.ai timed out after 60 s")
                : JobWire.Result(id: ask.id, status: 0, output: Self.detected())
        }
        let list = try list(fake, jobs: jobs)
        _ = try await list.look("mybox").get()
        #expect(await list.install(agent, on: "mybox")?.message == "\(agent.rawValue) didn't install: the download from claude.ai timed out after 60 s")
        jobs.caps = []
        let old = await list.install(agent, on: "mybox")
        #expect(old == BoxSetup.Failure(message: "mybox needs a kore-host update to do this over KoreNet", fix: .update))
        #expect(fake.calls.isEmpty, "\(fake.calls)")
    }

    /// 0.3.10b (O1, live): a box linked on KoreNet whose kore-host takes no jobs (0.3.10), never
    /// looked at (its look needs jobs too): an install said "Check mybox first", which can only fail
    /// the same way. It says the update it needs; nothing runs, over the link or SSH.
    @Test(arguments: [BoxAgent.claude, .codex])
    func anInstallOnAnOlderLinkedBoxNeverLookedAtSaysItNeedsAnUpdate(_ agent: BoxAgent) async throws {
        let fake = try deadSSH()
        defer { fake.finish() }
        let jobs = FakeJobs()
        jobs.caps = []
        let list = try list(fake, jobs: jobs)
        #expect(list.box("mybox")?.machine == nil)
        let said = await list.install(agent, on: "mybox")
        #expect(said == BoxSetup.Failure(message: "mybox needs a kore-host update to do this over KoreNet", fix: .update), "\(said?.message ?? "")")
        #expect(jobs.asks.isEmpty && fake.calls.isEmpty, "\(jobs.asks) \(fake.calls)")
    }

    @Test func aToolAndTheGitIdentityGoOverKoreNet() async throws {
        let fake = try deadSSH()
        defer { fake.finish() }
        let jobs = FakeJobs()
        jobs.answer = { ask in JobWire.Result(id: ask.id, status: 0, output: ask.job == .detect ? Self.detected() : "") }
        let list = try list(fake, jobs: jobs)
        _ = try await list.look("mybox").get()
        #expect(await list.installTool("rsync", on: "mybox") == nil)
        #expect(await list.setGitIdentity(name: "Soumil B", email: "s@example.com", on: "mybox") == nil)
        let sent = jobs.asks.filter { $0.job != .detect }
        #expect(sent.map(\.job) == [.tool, .git])
        #expect(sent[0].name == "rsync")
        #expect(sent[1].name == "Soumil B" && sent[1].email == "s@example.com")
        #expect(fake.calls.isEmpty, "\(fake.calls)")
    }

    /// A host key's Trust and Set up are SSH's: while the box is linked on KoreNet they never show
    /// (nor wait on anything); once it isn't, they do, as before.
    @Test func trustAndSetUpNeverShowWhileLinkedOnKoreNet() async throws {
        let fake = try deadSSH()
        defer { fake.finish() }
        let offer = BoxHostKey.Offer(ssh: "mybox-cf", fingerprints: ["ED25519 SHA256:x"], lines: ["mybox-cf ssh-ed25519 AAAA"], command: "ssh mybox-cf")
        let lines: [BoxList.Status] = [
            .failed(offer.line, .trust(offer)), .notSetUp, .noGrant, .failed("Couldn't set up", .setUp),
            .failed(BoxSetup.newKeyLine("mybox-cf", "ssh mybox-cf"), .copy("ssh mybox-cf")),
        ]
        let linked = try list(fake, jobs: FakeJobs())
        for line in lines {
            linked.injectStatus("mybox", line)
            #expect(linked.box("mybox")?.status == .ready, "\(line)")
        }
        let apart = try list(fake, jobs: nil)
        apart.injectStatus("mybox", .notSetUp)
        #expect(apart.box("mybox")?.status == .notSetUp)
        apart.injectStatus("mybox", .failed(offer.line, .trust(offer)))
        #expect(apart.box("mybox")?.status == .failed(offer.line, .trust(offer)))
        // Lines that aren't SSH's own stay while linked.
        linked.injectStatus("mybox", .failed("mybox didn't update · no room", .update))
        #expect(linked.box("mybox")?.status == .failed("mybox didn't update · no room", .update))
        #expect(fake.calls.isEmpty, "\(fake.calls)")
    }

    /// A list whose only box is one claimed over KoreNet (no SSH alias: its id is its only name),
    /// its link up while `jobs.up`.
    private func netOnly(_ fake: FakeSSH, _ jobs: FakeJobs) throws -> (BoxList, String) {
        let defaults = try #require(UserDefaults(suiteName: "boxjobs-\(UUID().uuidString)"))
        let directory = NodeDirectory(defaults: defaults)
        let device = UUID()
        directory.upsert(NodeDirectory.Entry(device: device, name: "mybox", ssh: nil, nodeKey: "nodekey:box", identityKey: Data([1]), enrolled: true))
        let list = BoxList(defaults: defaults, hosts: { [] }, cacheRoot: fake.root.appendingPathComponent("cache"), connection: { alias in
            HostConnection(alias: alias, cache: HostCache(alias: alias, root: fake.root.appendingPathComponent("conn"))) { FakeHost.pair().client }
        }) { alias, grant in BoxSetup(alias: alias, grant: grant, shell: fake.shell, binary: fake.binary()) }
        list.directory = { directory }
        list.findMac = { nil }
        list.netJobs = { _ in jobs.up ? jobs.jobs() : nil }
        list.onNet = { _ in jobs.up }
        list.netBox = { _ in nil }
        list.linkWait = .milliseconds(300)
        list.patience = .milliseconds(200)
        return (list, device.uuidString.lowercased())
    }

    /// 0.3.10b (NS2/NS4): with a KoreNet-only box's link down, its look and git went to SSH with
    /// its id as the alias. Never now: they wait for the link, then say it's down; Set up, Start and
    /// Update say the same. Once the link is back, all of it goes over the link (claude and codex).
    @Test(arguments: [BoxAgent.claude, .codex])
    func aBoxReachedOverKoreNetOnlyNeverGoesToSSH(_ agent: BoxAgent) async throws {
        let fake = try deadSSH()
        defer { fake.finish() }
        let jobs = FakeJobs()
        jobs.up = false
        var installed = false
        jobs.answer = { ask in
            if ask.job == .agent { installed = true }
            return JobWire.Result(id: ask.id, status: 0, output: ask.job == .detect ? Self.detected(installed ? ["has.\(agent.rawValue)=/home/me/.local/bin/\(agent.rawValue)"] : []) : "")
        }
        let (list, id) = try netOnly(fake, jobs)
        list.add(id)
        #expect(list.box(id) != nil, "a KoreNet-only box isn't listed")
        let down = BoxList.netOnlyLine(NodeNames.name(id))
        if case .failure(let why) = await list.look(id) { #expect(why.message == down) } else { Issue.record("a look with the link down found it") }
        #expect(await list.setGitIdentity(name: "S", email: "s@example.com", on: id)?.message == down)
        await list.act(.updateAnyway, on: id)
        #expect(list.box(id)?.status == .failed(down, .tryAgain))
        await list.act(.start, on: id)
        #expect(list.box(id)?.status == .failed(down, .tryAgain))
        // An install with nothing looked at says the same at once.
        #expect(await list.install(agent, on: id)?.message == down)
        #expect(fake.calls.isEmpty, "SSH to a KoreNet-only box: \(fake.calls)")
        // The link back while a look waits for it: the look goes over it, then the install.
        let looking = Task { await list.look(id) }
        try await Task.sleep(for: .milliseconds(100))
        jobs.up = true
        _ = try await looking.value.get()
        #expect(await list.install(agent, on: id) == nil)
        #expect(jobs.asks.map(\.job) == [.detect, .agent, .detect])
        #expect(fake.calls.isEmpty, "\(fake.calls)")
    }

    /// 0.3.10b (L2): Check again on a box Devices names by its KoreNet id, claimed there and not
    /// listed yet: it's listed, and its card says how it went (it was blank).
    @Test func checkAgainOnAKoreNetBoxGivesItsCardALine() async throws {
        let fake = try deadSSH()
        defer { fake.finish() }
        let jobs = FakeJobs()
        jobs.answer = { JobWire.Result(id: $0.id, status: 0, output: Self.detected()) }
        let (list, id) = try netOnly(fake, jobs)
        #expect(list.box(id) == nil)
        await list.act(.checkAgain, on: id)
        let box = try #require(list.box(id), "Check again left no card")
        #expect(box.status != .unknown || box.machine != nil, "\(box.status)")
        #expect(box.machine?.hostname == "mybox")
        #expect(fake.calls.isEmpty, "\(fake.calls)")
    }

    /// Not linked on KoreNet (the link down): SSH is the fallback, as before.
    @Test func withoutTheLinkSSHIsTheFallback() async throws {
        let fake = try deadSSH()
        defer { fake.finish() }
        let list = try list(fake, jobs: nil)
        if case .success = await list.look("mybox") { Issue.record("a dead SSH found the machine") }
        #expect(fake.calls.contains { $0.hasSuffix("# kore: detect") }, "\(fake.calls)")
    }
}
