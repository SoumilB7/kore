import Foundation
import KoreCore
import LinkProtocol
import Testing

@testable import HostClient

@MainActor
@Suite(.serialized)
struct BoxJobsOverNetTests {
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

    static func detected(_ more: [String] = []) -> String {
        (["uname=Linux x86_64", "uid=0", "home=/home/me", "hostname=mybox", "os.ID=ubuntu", "has.curl=/usr/bin/curl", "has.bash=/bin/bash",
          "has.tar=/usr/bin/tar", "has.git=/usr/bin/git", "has.apt-get=/usr/bin/apt-get", "has.npm=/usr/bin/npm"] + more).joined(separator: "\n") + "\n"
    }

    private func deadSSH() throws -> FakeSSH { try FakeSSH(status: 255, said: "ssh: connect to host 100.91.66.71 port 22: Operation timed out") }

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
        #expect(old == BoxList.needsUpdate("mybox"))
        #expect(fake.calls.isEmpty, "\(fake.calls)")
    }

    @Test(arguments: [BoxAgent.claude, .codex])
    func anInstallOnAnOlderLinkedBoxNeverLookedAtSaysItNeedsAnUpdate(_ agent: BoxAgent) async throws {
        let fake = try deadSSH()
        defer { fake.finish() }
        let jobs = FakeJobs()
        jobs.caps = []
        let list = try list(fake, jobs: jobs)
        #expect(list.box("mybox")?.machine == nil)
        let said = await list.install(agent, on: "mybox")
        #expect(said == BoxList.needsUpdate("mybox"), "\(said?.message ?? "")")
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
        linked.injectStatus("mybox", .failed("mybox didn't update · no room", .update))
        #expect(linked.box("mybox")?.status == .failed("mybox didn't update · no room", .update))
        #expect(fake.calls.isEmpty, "\(fake.calls)")
    }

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
        #expect(await list.install(agent, on: id)?.message == down)
        #expect(fake.calls.isEmpty, "SSH to a KoreNet-only box: \(fake.calls)")
        let looking = Task { await list.look(id) }
        try await Task.sleep(for: .milliseconds(100))
        jobs.up = true
        _ = try await looking.value.get()
        #expect(await list.install(agent, on: id) == nil)
        #expect(jobs.asks.map(\.job) == [.detect, .agent, .detect])
        #expect(fake.calls.isEmpty, "\(fake.calls)")
    }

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

    @Test func withoutTheLinkSSHIsTheFallback() async throws {
        let fake = try deadSSH()
        defer { fake.finish() }
        let list = try list(fake, jobs: nil)
        if case .success = await list.look("mybox") { Issue.record("a dead SSH found the machine") }
        #expect(fake.calls.contains { $0.hasSuffix("# kore: detect") }, "\(fake.calls)")
    }
}
