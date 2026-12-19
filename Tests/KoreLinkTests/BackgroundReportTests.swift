import AgentTools
import Foundation
import KoreCore
@testable import src
import Testing
@testable import KoreLink
@testable import KoreUI

extension AgentChannelTests.SendWakeTests {
    @MainActor final class Grace {
        var held: [@MainActor () -> Void] = []

        init() {
            Chat.arsenalSchedule = { [unowned self] delay, work in
                if delay == Chat.arsenalBackgroundGrace { held.append(work) } else { Task { @MainActor in work() } }
            }
        }

        func run() {
            let due = held
            held = []
            due.forEach { $0() }
        }
    }

    func shell(_ id: String, _ kind: ActiveCommand.Kind = .shell) -> ChatEvent {
        .commandStarted(ActiveCommand(id: id, kind: kind, title: id, startedAt: .now, owner: .main))
    }

    func backgroundAgent(_ id: String) -> ChatEvent {
        .agentSpawned(AgentInfo(id: id, parent: .main, toolId: nil, name: id, type: nil, model: nil, prompt: nil, background: true))
    }

    func quiet() async { for _ in 0..<300 { await Task.yield() } }

    func turn(_ backend: WakeBackend, _ id: String, during: [ChatEvent]) {
        backend.sink.yield(.turnStarted(id, origin: .user, at: .now))
        work(backend, id)
        for event in during { backend.sink.yield(event) }
        backend.sink.yield(.turnFinished(id, .completed, duration: nil))
    }

    @Test(arguments: ["claude", "codex"])
    func aBackgroundShellHoldsTheReportUntilTheTurnItWakesEnds(other: String) async throws {
        let (rig, b) = try reportRig("claude", other, "Builder")
        defer { done(rig) }
        let grace = Grace()
        _ = try await send(rig, "Builder", "run the storylines")
        let cliB = try await backend(of: "run the storylines")
        turn(cliB, "t1", during: [shell("c1")])
        await quiet()
        #expect(reports().isEmpty && b.arsenalReportHeld && b.arsenalReportTo != nil, "\(reports())")
        cliB.sink.yield(.commandEnded(id: "c1", .completed, at: .now))
        await quiet()
        cliB.sink.yield(.turnStarted("t2", origin: .user, at: .now))
        await quiet()
        grace.run()
        await quiet()
        #expect(reports().isEmpty, "not before the woken turn ends: \(reports())")
        work(cliB, "t2")
        cliB.sink.yield(.turnFinished("t2", .completed, duration: nil))
        #expect(await settles { reports() == [line(b, .endedTurn)] }, "\(reports())")
        grace.run()
        await quiet()
        #expect(reports().count == 1)
    }

    @Test(arguments: ["claude", "codex"])
    func aBackgroundAgentHoldsTheReportUntilItEnds(other: String) async throws {
        let (rig, b) = try reportRig("claude", other, "Builder")
        defer { done(rig) }
        let grace = Grace()
        _ = try await send(rig, "Builder", "review it")
        let cliB = try await backend(of: "review it")
        turn(cliB, "t1", during: [backgroundAgent("a1")])
        await quiet()
        #expect(reports().isEmpty && b.arsenalBackgroundBusy)
        cliB.sink.yield(.agentFinished(id: "a1", .completed, result: "Done"))
        await quiet()
        #expect(reports().isEmpty && grace.held.count == 1)
        grace.run()
        #expect(await settles { reports() == [line(b, .endedTurn)] }, "\(reports())")
    }

    @Test(arguments: ["claude", "codex"])
    func stoppedBackgroundWorkReportsStopped(other: String) async throws {
        let (rig, b) = try reportRig("claude", other, "Builder")
        defer { done(rig) }
        let grace = Grace()
        _ = try await send(rig, "Builder", "serve it")
        let cliB = try await backend(of: "serve it")
        turn(cliB, "t1", during: [shell("c1")])
        cliB.sink.yield(.commandEnded(id: "c1", .stopped(by: .user), at: .now))
        await quiet()
        grace.run()
        #expect(await settles { reports() == [line(b, .stopped)] }, "\(reports())")
    }

    @Test(arguments: ["claude", "codex"])
    func anEndedCLIReportsAtOnceWhileHeld(other: String) async throws {
        let (rig, b) = try reportRig("claude", other, "Builder")
        defer { done(rig) }
        let grace = Grace()
        _ = try await send(rig, "Builder", "build it")
        let cliB = try await backend(of: "build it")
        turn(cliB, "t1", during: [shell("c1")])
        await quiet()
        cliB.sink.yield(.exited(status: 1))
        #expect(await settles { reports().count == 1 }, "\(reports())")
        #expect(reports().first?.contains("its CLI ended") == true && grace.held.isEmpty && !b.arsenalReportHeld)
    }

    @Test(arguments: ["claude", "codex"])
    func aCardIsSaidAtOnceWithBackgroundWork(other: String) async throws {
        let (rig, b) = try reportRig("claude", other, "Builder")
        defer { done(rig) }
        _ = Grace()
        _ = try await send(rig, "Builder", "push it")
        let cliB = try await backend(of: "push it")
        let card = Approval(id: "r1", title: "Allow git push?", detail: nil, body: "git push", canAlwaysAllow: false, questions: [])
        cliB.sink.yield(.turnStarted("t1", origin: .user, at: .now))
        cliB.sink.yield(shell("c1"))
        cliB.sink.yield(.approvalRequested(card))
        #expect(await settles { reports() == [line(b, .waitingOnCard, last: "Allow git push?")] }, "\(reports())")
    }

    @Test(arguments: ["claude", "codex"])
    func anArmedJobHoldsNothing(other: String) async throws {
        let (rig, b) = try reportRig("claude", other, "Builder")
        defer { done(rig) }
        _ = Grace()
        _ = try await send(rig, "Builder", "watch it")
        let cliB = try await backend(of: "watch it")
        turn(cliB, "t1", during: [shell("cron", .scheduled)])
        #expect(await settles { reports() == [line(b, .endedTurn)] }, "\(reports())")
        #expect(!b.arsenalReportHeld)
    }

    @Test(arguments: ["claude", "codex"])
    func theOwnersMessageWhileHeldKeepsIt(other: String) async throws {
        let (rig, b) = try reportRig("claude", other, "Builder")
        defer { done(rig) }
        let grace = Grace()
        _ = try await send(rig, "Builder", "run it")
        let cliB = try await backend(of: "run it")
        turn(cliB, "t1", during: [shell("c1")])
        await quiet()
        b.draft = "actually, wait"
        b.send()
        #expect(b.arsenalReportTo != nil)
        cliB.sink.yield(.commandEnded(id: "c1", .completed, at: .now))
        await quiet()
        grace.run()
        turn(cliB, "t2")
        #expect(await settles { !reports().isEmpty }, "\(reports())")
        #expect(reports().contains { $0.contains(Chat.ownerJoinedLine) }, "\(reports())")
    }
}
