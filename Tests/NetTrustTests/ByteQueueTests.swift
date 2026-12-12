import Foundation
import Tailnet
import Testing

@Suite("byte queue")
struct ByteQueueTests {
    @Test func aFloodThroughAQueueLeavesOnlyWhatItHas() {
        var queue = Data()
        var sent: UInt8 = 0
        var taken: UInt8 = 0
        var worst = 0
        for round in 0..<1024 {
            let piece = Data((0..<(64 * 1024)).map { _ in defer { sent &+= 1 }; return sent })
            queue.append(piece)
            let take = min(queue.count, 40 * 1024 + (round % 7) * 9 * 1024)
            #expect(queue.prefix(take).allSatisfy { byte in defer { taken &+= 1 }; return byte == taken })
            queue.dropFront(take)
            worst = max(worst, queue.startIndex - max(queue.count, 64 * 1024))
        }
        #expect(worst <= 0)
        #expect(queue.count < 1024 * 1024)
        queue.dropFront(queue.count)
        #expect(queue.isEmpty)
    }
}
