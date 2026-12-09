import Foundation
import HostClient
import Observation
import Testing

@MainActor @Observable final class ObservedFlag {
    var on = false
}

@MainActor
@Suite("Observed until", .timeLimit(.minutes(1)))
struct ObservedUntilTests {
    @Test func aChangeThatMakesItHoldEndsTheWait() async {
        let flag = ObservedFlag()
        let waiting = Task { @MainActor in await Observed.until { flag.on } }
        await Task.yield()
        flag.on = true
        await waiting.value
        #expect(flag.on)
    }

    @Test func aWaitWhoseObjectIsGoneEnds() async {
        var flag: ObservedFlag? = ObservedFlag()
        let waiting = Task { @MainActor [weak flag] in await Observed.until { flag?.on ?? false } }
        await Task.yield()
        flag = nil
        await waiting.value
        #expect(flag == nil)
    }
}
