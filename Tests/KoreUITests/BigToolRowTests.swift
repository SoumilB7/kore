import Foundation
import Testing

@testable import src

@Suite("big tool rows")
@MainActor
struct BigToolRowTests {
    static let line = String(repeating: "<path d=\"M0 0L10 10\"/>", count: 40) + "\n"

    @Test func aWholeOutputHandedOverAtOnceIsKeptLikeAStreamedOne() {
        let huge = String(repeating: Self.line, count: 2_200) + "the end\n"
        #expect(huge.utf8.count > 1_900_000)
        let log = TranscriptLog()
        log.toolStarted(id: "t1", name: "Run", detail: "python3 - <<'EOF'")
        log.toolFinished(id: "t1", output: huge, isError: false)
        let kept = log.entries.last { $0.kind == .tool }?.result ?? ""
        #expect(kept.utf8.count <= TranscriptLog.streamedKept * 2 + 64)
        #expect(kept.hasPrefix(TranscriptLog.streamedCut) && kept.hasSuffix("the end\n"))
        log.toolStarted(id: "t2", name: "Run", detail: "ls")
        log.toolFinished(id: "t2", output: "a\nb", isError: false)
        #expect(log.entries.last { $0.kind == .tool }?.result == "a\nb")
    }
}
