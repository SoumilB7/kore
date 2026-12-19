import Foundation
import KoreCore
import Testing

@testable import KoreHost
@testable import LinkProtocol
@testable import src

extension ChatOpsTests {
    @Test func aSendResentAfterADropIsTakenOnce() async throws {
        let backend = StreamStandIn()
        let (rig, hc) = try rig(backend)
        defer { rig.finish() }
        #expect(rig.host.apply(.send(chatId: hc.id, text: "first"), id: "c9.ab12", control: .act) { _ in }?.ok == true)
        try await until { hc.chat?.transcriptView.entries.contains { $0.kind == .answer } == true && hc.chat?.isBusy == false }
        #expect(rig.host.apply(.send(chatId: hc.id, text: "first"), id: "c9.ab12", control: .act) { _ in }?.ok == true)
        #expect(rig.host.apply(.send(chatId: hc.id, text: "second"), id: "c10.ab12", control: .act) { _ in }?.ok == true)
        try await until { backend.calls.contains { $0.hasPrefix("send second") } }
        #expect(backend.calls.filter { $0.hasPrefix("send first") }.count == 1, "\(backend.calls)")
    }

    @MainActor final class Wakes {
        var due: [DispatchWorkItem] = []
    }

    @Test func aHeldSendGoesAtTheResetAfterItsChatRested() async throws {
        let backend = StreamStandIn()
        let keptRoot = ArsenalRecords.root.value
        let (rig, hc) = try rig(backend)
        HostDaemon.keepSenders(rig.paths)
        defer {
            ArsenalRecords.root.value = keptRoot
            rig.finish()
        }
        let wakes = Wakes()
        let before = HostDaemon.heldWakeAfter
        HostDaemon.heldWakeAfter = { _, wake in wakes.due.append(wake) }
        defer { HostDaemon.heldWakeAfter = before }
        #expect(rig.host.apply(.send(chatId: hc.id, text: "first"), id: "s1", control: .act) { _ in }?.ok == true)
        try await until { hc.chat?.transcriptView.entries.contains { $0.kind == .answer } == true && hc.chat?.isBusy == false }
        let chat = try #require(hc.chat)
        backend.sink.yield(.turnStarted("t9", origin: .user, at: .now))
        backend.sink.yield(.turnFinished("t9", .limited("You've hit your limit", resetsAt: Date(timeIntervalSince1970: 4_000_000_000)), duration: nil))
        try await until { chat.limitReset != nil && !chat.isBusy }
        chat.queueSend("after the reset")
        #expect(chat.heldCount == 1)
        rig.host.sleep(hc)
        #expect(hc.chat == nil && wakes.due.count == 1)
        wakes.due.first?.perform()
        try await until { backend.calls.contains { $0.hasPrefix("send after the reset") } }
    }
}
