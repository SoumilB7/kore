import Foundation
@testable import KoreNet
import KoreTrust
import Tailnet
import Testing
#if canImport(Darwin)
import Darwin
#endif

@Suite("bulk bytes")
struct BulkMemoryTests {
    @Test func a100MBPipeHoldsWhatItHasNotWhatItCarried() throws {
        let piece = PipeWire.encode(.data(Data((0..<PipeWire.chunk).map { UInt8(truncatingIfNeeded: $0) })))
        let frame = NetFrame(queue: .stream, stream: PipeWire.data, payload: piece).encoded
        var wire = Data()
        for _ in 0..<17 { wire.append(frame) }
        var decoder = NetFrameDecoder(preAuth: false)
        var pending = Data()
        var (passed, offset, worstDecoder, worstPending) = (0, 0, 0, 0)
        while passed < 100 << 20 {
            let end = min(offset + (64 << 10), wire.count)
            let bytes = Data(wire[offset..<end])
            offset = end == wire.count ? 0 : end
            for message in try decoder.feed(bytes) where message.stream == PipeWire.data {
                guard case .data(let chunk)? = PipeWire.decode(message.payload) else { continue }
                pending.append(chunk)
                while pending.count >= 30_000 {
                    let n = min(pending.count, 40_000)
                    pending.dropFront(n)
                    passed += n
                }
                worstPending = max(worstPending, pending.endIndex)
            }
            worstDecoder = max(worstDecoder, decoder.held)
        }
        #expect(worstDecoder < 1 << 20, "decoder storage peaked at \(worstDecoder) bytes")
        #expect(worstPending < 1 << 20, "pending storage peaked at \(worstPending) bytes")
    }

    @Test func framesWaitingForCreditAreNotSendable() {
        var scheduler = NetScheduler(credit: 0)
        scheduler.enqueue(Data(count: 100_000), queue: .stream, stream: 2)
        #expect(!scheduler.isEmpty && !scheduler.canSend && scheduler.next() == nil)
        scheduler.enqueue(Data("cmd".utf8), queue: .interactive, stream: 1)
        #expect(scheduler.canSend)
        #expect(scheduler.next()?.stream == 1)
        #expect(!scheduler.canSend)
        scheduler.grant(64 * 1024)
        #expect(scheduler.canSend && scheduler.next()?.stream == 2)
    }

    @Test func aSpliceWaitingForCreditWaitsNotSpins() throws {
        signal(SIGPIPE, SIG_IGN)
        let p = try Pairing()
        let (c, s) = try p.connect()
        let far = s.descriptor
        _ = fcntl(far, F_SETFL, fcntl(far, F_GETFL) & ~O_NONBLOCK)
        let draining = Thread {
            var sink = [UInt8](repeating: 0, count: 65536)
            while read(far, &sink, sink.count) > 0 {}
        }
        draining.start()
        var fds: [Int32] = [-1, -1]
        #expect(pipe(&fds) == 0)
        let writer = fds[1]
        let feeding = Thread {
            let block = [UInt8](repeating: 7, count: 65536)
            for _ in 0..<64 { guard write(writer, block, block.count) > 0 else { break } }
            close(writer)
        }
        feeding.start()
        let splice = PipeSplice(session: c, input: fds[0], output: nil, server: false)
        let done = DispatchSemaphore(value: 0)
        let ran = Thread {
            _ = splice.run()
            done.signal()
        }
        ran.start()
        Thread.sleep(forTimeInterval: 0.3)
        splice.stop("test")
        #expect(done.wait(timeout: .now() + 5) == .success)
        #expect(splice.turns < 50, "\(splice.turns) turns in 300 ms")
        _ = shutdown(far, SHUT_RDWR)
    }
}
