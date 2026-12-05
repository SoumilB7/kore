import Foundation
import Tailnet
import Testing

/// A byte queue that carries a flood holds what it has, not everything it ever carried (0.3.12:
/// kore-host's terminal scrollback and socket outbox grew 20 MB/s under a terminal flood).
@Suite("byte queue")
struct ByteQueueTests {
    @Test func aFloodThroughAQueueLeavesOnlyWhatItHas() {
        var queue = Data()
        var sent: UInt8 = 0
        var taken: UInt8 = 0
        var worst = 0
        // 64 MB through a queue kept under 1 MB, in uneven pieces, as an outbox drains.
        for round in 0..<1024 {
            let piece = Data((0..<(64 * 1024)).map { _ in defer { sent &+= 1 }; return sent })
            queue.append(piece)
            let take = min(queue.count, 40 * 1024 + (round % 7) * 9 * 1024)
            // What comes off the front is what went in, in order.
            #expect(queue.prefix(take).allSatisfy { byte in defer { taken &+= 1 }; return byte == taken })
            queue.dropFront(take)
            worst = max(worst, queue.startIndex - max(queue.count, 64 * 1024))
        }
        // `startIndex` is how far the storage runs before what's held: never past what it holds.
        #expect(worst <= 0)
        #expect(queue.count < 1024 * 1024)
        queue.dropFront(queue.count)
        #expect(queue.isEmpty)
    }
}
