import AppKit
import Testing

@testable import KoreUI

@Suite("Kore's NSApp")
struct KoreApplicationTests {
    @Test func noTaskOrATaskWhoseJobRunsIsLeftAlone() async {
        #expect(!KoreApplication.leftAJob(), "in a test's task: its job runs below")
        #expect(await Task.detached { KoreApplication.leftAJob() }.value == false)
        #expect(await MainActor.run { KoreApplication.leftAJob() } == false)
        let thread = await withCheckedContinuation { done in
            Thread { done.resume(returning: KoreApplication.leftAJob()) }.start()
        }
        #expect(!thread, "no task on a plain thread")
    }
}
