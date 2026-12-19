import Foundation
import KoreCore
import Testing

@testable import KoreHost
@testable import src

@MainActor
@Suite("Box resource guard", .serialized)
struct HostResourceGuardTests {
    func chat(_ provider: String) throws -> Chat {
        Chat(provider: try #require(Registry.provider(provider)), folder: URL(fileURLWithPath: "/tmp/kore-box-guard-tests"), resume: nil, fork: nil,
             modeMemory: ModeMemory(defaults: nil), compactMemory: AutoCompactMemory(defaults: nil), services: HostServices())
    }

    static let atOnce: @Sendable (@escaping @Sendable () -> Void, @escaping @MainActor @Sendable () -> Void) -> Void = { end, ended in
        end()
        MainActor.assumeIsolated { ended() }
    }

    final class Held: @unchecked Sendable {
        var ends: [(() -> Void, @MainActor () -> Void)] = []
    }

    @Test func theBoxSaysItStoppedOnlyOnceTheCommandIsGone() throws {
        let c = try chat("codex")
        defer { c.close() }
        let system = MadeUpGuardSystem(rootPID: 990_805)
        GuardRoots.shared.register(system.root.pid, start: system.root.start, owner: .chat(c.id.uuidString))
        defer { GuardRoots.shared.ended(system.root.pid) }
        let held = Held()
        let g = HostResourceGuard(system: system, ram: 8 << 30, chats: { [c] }, terminals: { [] }, showOnTerminal: { _, _ in },
                                  ending: { end, ended in held.ends.append((end, ended)) })
        #expect(run(g, system).filter { if case .stop = $0 { true } else { false } }.count == 1)
        #expect(system.ended.isEmpty && !c.interruptedForResources)
        for (end, ended) in held.ends { end(); ended() }
        #expect(Set(system.ended.map(\.pid)) == [system.shell.pid, system.runaway.pid])
        #expect(c.interruptedForResources && c.resourcesOn == "the box")
    }

    func run(_ g: HostResourceGuard, _ system: MadeUpGuardSystem) -> [GuardAction] {
        var out: [GuardAction] = []
        for at in stride(from: 0.0, through: 240, by: 2) { out += g.decide(system.reading(at: at), processes: system.processes()) }
        return out
    }

    @Test(arguments: ["claude", "codex"])
    func theBoxEndsItsChatsRunawayAndSaysSoInTheChat(_ provider: String) throws {
        let c = try chat(provider)
        defer { c.close() }
        let system = MadeUpGuardSystem(rootPID: provider == "claude" ? 990_801 : 990_802)
        GuardRoots.shared.register(system.root.pid, start: system.root.start, owner: .chat(c.id.uuidString))
        defer { GuardRoots.shared.ended(system.root.pid) }
        let g = HostResourceGuard(system: system, ram: 8 << 30, chats: { [c] }, terminals: { [] }, showOnTerminal: { _, _ in }, ending: Self.atOnce)
        let actions = run(g, system)
        #expect(actions.filter { if case .stop = $0 { true } else { false } }.count == 1)
        #expect(Set(system.ended.map(\.pid)) == [system.shell.pid, system.runaway.pid])
        #expect(c.interruptedForResources && c.resourcesOn == "the box")
    }

    @Test func aBoxTerminalsRunawayEndsWithItsLineInTheTerminal() {
        let system = MadeUpGuardSystem(rootPID: 990_803, name: "node", arguments: ["node", "server.js"])
        GuardRoots.shared.register(system.root.pid, start: system.root.start, owner: .terminal("p1"))
        defer { GuardRoots.shared.ended(system.root.pid) }
        var shown: [(String, String)] = []
        let g = HostResourceGuard(system: system, ram: 8 << 30, chats: { [] }, terminals: { ["p1"] }, showOnTerminal: { shown.append(($0, $1)) }, ending: Self.atOnce)
        _ = run(g, system)
        #expect(Set(system.ended.map(\.pid)) == [system.shell.pid, system.runaway.pid])
        #expect(shown.contains { $0.0 == "p1" && $0.1.hasPrefix("⚠ Kore stopped `node server.js`") })
    }

    @Test func aProcessOutsideTheBoxsChatsAndTerminalsIsNeverEnded() {
        let system = MadeUpGuardSystem(rootPID: 990_804)
        GuardRoots.shared.register(system.root.pid, start: system.root.start, owner: .chat("closed-chat"))
        defer { GuardRoots.shared.ended(system.root.pid) }
        let g = HostResourceGuard(system: system, ram: 8 << 30, chats: { [] }, terminals: { [] }, showOnTerminal: { _, _ in }, ending: Self.atOnce)
        #expect(!run(g, system).contains { if case .stop = $0 { true } else { false } })
        #expect(system.ended.isEmpty)
    }

    @Test func theBoxsLineMarksTheBoxChatOnTheMac() throws {
        let c = try chat("claude")
        defer { c.close() }
        c.dispatch(.notice("⚠ Kore stopped `python3 train.py` (3.0 GB, growing 1.5 GB/min): the box was minutes from running out of memory.", isError: true), own: false)
        #expect(c.interruptedForResources && c.resourcesOn == "the box")
        let other = try chat("codex")
        defer { other.close() }
        other.dispatch(.notice("⚠ Kore stopped `x`", isError: true), own: true)
        other.dispatch(.notice("Some other error", isError: true), own: false)
        #expect(!other.interruptedForResources)
    }
}
