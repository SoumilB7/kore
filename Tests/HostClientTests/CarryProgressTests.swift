import Foundation
import HostClient
import Testing

struct CarryProgressTests {
    @Test func rsyncsProgressLinesAddUpFileByFile() {
        var progress = RsyncProgress()
        progress.feed(Data("./\nbig.bin\n     1048576   5%   10.00MB/s    0:00:19\r".utf8))
        #expect(progress.bytes == 1_048_576)
        progress.feed(Data("    10485760  50%   10.00MB/s    0:00:01\r    20000000 100%  185.47MB/s    0:00:00 (xfer#1, to-check=1/3)\n".utf8))
        #expect(progress.bytes == 20_000_000)
        progress.feed(Data("a.txt\n      1,2".utf8))
        #expect(progress.bytes == 20_000_000)
        progress.feed(Data("34 100%    1.00kB/s    0:00:00 (xfr#2, to-chk=0/3)\r\n".utf8))
        #expect(progress.bytes == 20_001_234)
        progress.feed(Data("sent 20001400 bytes  received 64 bytes\ntotal size is 20001234  speedup is 1.00\n".utf8))
        #expect(progress.bytes == 20_001_234)
    }

    @Test func theMeterTakesTheHigherOfSaidAndLanded() {
        let meter = CarryMeter()
        meter.set(5)
        meter.land(10)
        #expect(meter.value == 10)
        meter.land(7)
        #expect(meter.value == 10)
        meter.set(20)
        #expect(meter.value == 20)
        meter.reset()
        #expect(meter.value == 0)
    }

    @MainActor @Test func theLandedPollStopsWithItsCopy() async throws {
        let meter = CarryMeter()
        var calls = 0
        let poll = LandedPoll.start(every: .milliseconds(20), into: meter) {
            calls += 1
            return Int64(calls) * 1000
        }
        for _ in 0..<300 where calls < 3 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(calls >= 3 && meter.value >= 3000)
        poll.cancel()
        try await Task.sleep(for: .milliseconds(30))
        let after = calls
        try await Task.sleep(for: .milliseconds(150))
        #expect(calls == after)
    }

    @Test func aPipeBetweenTwoStagesIsCountedAsItPasses() async {
        final class Count: @unchecked Sendable {
            let lock = NSLock()
            var bytes = 0
            var text = ""
        }
        let count = Count()
        let spawn = Spawn()
        let failed = await spawn.run(
            [["/bin/sh", "-c", "head -c 3000000 /dev/zero"], ["/bin/sh", "-c", "wc -c"]],
            passed: { n in count.lock.withLock { count.bytes += n } })
        #expect(failed == nil && count.bytes == 3_000_000)
        let said = await Spawn().run([["/bin/sh", "-c", "printf 'one\\ntwo\\n'"]], output: { data in count.lock.withLock { count.text += String(decoding: data, as: UTF8.self) } })
        #expect(said == nil && count.text == "one\ntwo\n")
        #expect(await Spawn().run([["/bin/sh", "-c", "echo nope >&2; exit 3"]]) == "nope")
    }

    @Test func outputComesBeforeTheProcessEnds() async {
        let seen = FileManager.default.temporaryDirectory.appendingPathComponent("kore-seen-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: seen) }
        final class Text: @unchecked Sendable {
            let lock = NSLock()
            var text = ""
        }
        let got = Text()
        let script = "printf 'first\\n'; i=0; while [ ! -e \"$1\" ] && [ $i -lt 500 ]; do sleep 0.01; i=$((i+1)); done; [ -e \"$1\" ] && printf 'second\\n' || printf 'late\\n'"
        let said = await Spawn().run([["/bin/sh", "-c", script, "sh", seen.path]], output: { data in
            got.lock.withLock {
                got.text += String(decoding: data, as: UTF8.self)
                if got.text.contains("first") { FileManager.default.createFile(atPath: seen.path, contents: nil) }
            }
        })
        #expect(said == nil && got.text == "first\nsecond\n")
    }
}
