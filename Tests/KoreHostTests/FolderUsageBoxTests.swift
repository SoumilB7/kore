import Foundation
import Testing

@testable import KoreCore
@testable import KoreHost
@testable import LinkProtocol

/// `fs.usage`: a box folder's Info, counted by the box itself (the Mac only asks and shows), in
/// its home or a served folder only, never through a link out, its totals as it goes and its
/// stop.
@Suite("kore-host folder info", .serialized)
struct FolderUsageBoxTests {
    private struct Rig {
        let root: String
        let home: String
        let work: String
        let outside: String
        var files: HostFiles { HostFiles(home: home, served: [work]) }

        init() throws {
            root = "/tmp/khu-\(UUID().uuidString.prefix(8))"
            home = root + "/home"
            work = home + "/work"
            outside = root + "/secret"
            for folder in [work + "/src/deep", outside] {
                try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
            }
            try Data(repeating: 1, count: 32 * 1024).write(to: URL(fileURLWithPath: work + "/src/a.bin"))
            try Data("deep\n".utf8).write(to: URL(fileURLWithPath: work + "/src/deep/b.md"))
            try Data("hello\n".utf8).write(to: URL(fileURLWithPath: work + "/a.txt"))
            try Data(repeating: 2, count: 1024 * 1024).write(to: URL(fileURLWithPath: outside + "/key.bin"))
            try FileManager.default.createSymbolicLink(atPath: work + "/escape", withDestinationPath: outside)
        }

        func finish() { try? FileManager.default.removeItem(atPath: root) }
    }

    /// A clock that moves a second each time it's read: every total is due.
    final class Ticks: @unchecked Sendable {
        private let lock = NSLock()
        private var now = Date(timeIntervalSince1970: 0)
        func next() -> Date { lock.withLock { now = now.addingTimeInterval(1); return now } }
    }

    @Test func aServedFolderIsCountedHereLinksAsThemselves() throws {
        let rig = try Rig()
        defer { rig.finish() }
        let result = rig.files.usage(id: "1", path: rig.work, run: UsageRun())
        let usage = try #require(result.usage)
        #expect(result.ok && result.path == rig.work)
        #expect(usage.done && !usage.limited && usage.files == 4 && usage.folders == 2, "a.bin, b.md, a.txt and the link")
        #expect(usage.bytes < 512 * 1024, "the MB behind the link isn't counted: \(usage.bytes)")
        #expect(usage.biggest.first?.name == "src" && usage.biggest.first?.folder == true)
        // The box's home too.
        #expect(rig.files.usage(id: "2", path: rig.home, run: UsageRun()).ok)
    }

    @Test func outsideThroughALinkOrNotAFolderIsRefused() throws {
        let rig = try Rig()
        defer { rig.finish() }
        let files = rig.files
        #expect(files.usage(id: "1", path: rig.outside, run: UsageRun()).code == .deniedPath)
        #expect(files.usage(id: "2", path: rig.work + "/escape", run: UsageRun()).code == .deniedPath)
        #expect(files.usage(id: "3", path: rig.work + "/a.txt", run: UsageRun()).code == .goneFile)
        #expect(files.usage(id: "4", path: rig.work + "/gone", run: UsageRun()).ok == false)
        #expect(LinkPolicy.checkBox(.fsUsage, ControlArgs(path: rig.work), nil, control: .full) == .allow)
        #expect(LinkPolicy.checkBox(.fsUsage, ControlArgs(path: rig.work), nil, control: .standard) != .allow)
        #expect(LinkPolicy.checkBox(.fsUsage, ControlArgs(path: "work"), nil, control: .full) != .allow)
    }

    @Test func totalsGoAsItCountsAndAStopEndsIt() throws {
        let rig = try Rig()
        defer { rig.finish() }
        final class Said: @unchecked Sendable {
            let lock = NSLock()
            var totals: [FolderUsage] = []
            func add(_ usage: FolderUsage) { lock.withLock { totals.append(usage) } }
            var all: [FolderUsage] { lock.withLock { totals } }
        }
        let said = Said()
        let ticks = Ticks()
        let run = UsageRun(every: 2, clock: { ticks.next() }) { said.add($0) }
        let result = rig.files.usage(id: "1", path: rig.work, run: run)
        #expect(result.ok && said.all.count == 3 && said.all.allSatisfy { !$0.done })
        #expect(said.all.map(\.bytes) == said.all.map(\.bytes).sorted(), "they only grow")
        // Throttled: a clock that stands still lets one through.
        let still = Said()
        let quiet = UsageRun(every: 1, clock: { Date(timeIntervalSince1970: 5) }) { still.add($0) }
        _ = rig.files.usage(id: "2", path: rig.work, run: quiet)
        #expect(still.all.count == 1)
        // Stopped as it starts: refused, nothing more said.
        let stopped = UsageRun()
        stopped.cancel()
        let cancelled = rig.files.usage(id: "3", path: rig.work, run: stopped)
        #expect(!cancelled.ok && cancelled.message == "Cancelled." && cancelled.usage == nil)
        // The wire carries it whole.
        let usage = try #require(result.usage)
        let event = try JSONDecoder().decode(FilesUsage.self, from: JSONEncoder().encode(FilesUsage(id: "1", usage: usage)))
        #expect(event.usage == usage && event.t == "fs.usage")
    }
}
