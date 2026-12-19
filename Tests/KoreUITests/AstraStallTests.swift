import Foundation
import Testing

@testable import KoreUI
@testable import src

@MainActor
@Suite("astra: a stall waits for the CLI")
struct AstraStallTests {
    func running(_ provider: ProviderDescriptor) -> (Chat, SuspendingClock.Instant) {
        let chat = Chat(provider: provider, folder: URL(fileURLWithPath: "/tmp/kore-astra-stall"))
        chat.status.setRunning(true)
        let start = SuspendingClock.now
        chat.awakeNow = { start }
        chat.dispatch(.turnStarted("t1", origin: .user, at: .now))
        return (chat, start)
    }

    @Test(arguments: [ProviderDescriptor.claude, .codex])
    func theNetworkComingBackLeavesTheCLIsRetryingAndNoStallUntilItGivesUp(_ provider: ProviderDescriptor) {
        let (chat, start) = running(provider)
        chat.dispatch(.connection(.retrying(attempt: 3, of: 10)))
        chat.networkMoved()
        #expect(chat.connection != .ok, "the network can't say the CLI is fine")
        chat.awakeNow = { start.advanced(by: .seconds(28_289)) }
        chat.checkStall()
        #expect(chat.connection != .stalled, "no Retry while the CLI still retries")
        chat.dispatch(.connection(.ok))
        chat.dispatch(.text("b1", .answer, "back", agent: .main))
        chat.awakeNow = { start.advanced(by: .seconds(28_289 + 60)) }
        chat.checkStall()
        #expect(chat.connection == .ok)
        chat.awakeNow = { start.advanced(by: .seconds(28_289 + 91)) }
        chat.checkStall()
        #expect(chat.connection == .stalled, "a real stall still shows")
        chat.status.setRunning(false)
    }

    @Test(arguments: [ProviderDescriptor.claude, .codex])
    func aQuietCLIStallsByAwakeTimeOnly(_ provider: ProviderDescriptor) {
        let (chat, start) = running(provider)
        chat.networkMoved()
        #expect(chat.connection == .ok)
        chat.awakeNow = { start.advanced(by: .seconds(80)) }
        chat.checkStall()
        #expect(chat.connection == .ok)
        chat.awakeNow = { start.advanced(by: .seconds(91)) }
        chat.checkStall()
        #expect(chat.connection == .stalled)
        chat.status.setRunning(false)
    }
}
