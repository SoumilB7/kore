import Foundation
import Testing

@testable import KoreCore

/// A folder's Info, counted (the owner, 2026-12-04): totals, its three biggest entries, the
/// newest change, the limit ("at least"), the stop, and the disk walk's rules (links not
/// followed, a hard-linked file once).
@Suite("folder usage")
struct FolderUsageTests {
    /// A walk from a list.
    struct Listed: FolderWalkSource {
        var entries: [FolderWalkEntry]
        var given = 0
        mutating func next() -> FolderWalkEntry? {
            guard given < entries.count else { return nil }
            defer { given += 1 }
            return entries[given]
        }
    }

    static func tree() -> [FolderWalkEntry] {
        [
            FolderWalkEntry(top: nil, isFolder: true, bytes: 4096, modified: 1_000),
            FolderWalkEntry(top: "node_modules", isTop: true, isFolder: true, bytes: 4096, modified: 2_000),
            FolderWalkEntry(top: "node_modules", isFolder: false, bytes: 900_000, modified: 3_000),
            FolderWalkEntry(top: "node_modules", isFolder: true, bytes: 4096, modified: 2_500),
            FolderWalkEntry(top: "node_modules", isFolder: false, bytes: 100_000, modified: 9_000),
            FolderWalkEntry(top: "video.mov", isTop: true, isFolder: false, bytes: 600_000, modified: 4_000),
            FolderWalkEntry(top: "b.txt", isTop: true, isFolder: false, bytes: 4096, modified: 5_000),
            FolderWalkEntry(top: "a.txt", isTop: true, isFolder: false, bytes: 4096, modified: 6_000),
        ]
    }

    @Test func totalsTheBiggestThreeAndTheNewestChange() {
        var source = Listed(entries: Self.tree())
        let usage = FolderCounting.run(&source, cancelled: { false }, progress: { _ in })
        #expect(usage == FolderUsage(
            bytes: 4096 * 5 + 900_000 + 100_000 + 600_000, files: 5, folders: 2,
            biggest: [.init(name: "node_modules", bytes: 1_008_192, folder: true), .init(name: "video.mov", bytes: 600_000, folder: false),
                      .init(name: "a.txt", bytes: 4096, folder: false)],
            modified: 9_000, done: true))
    }

    @Test func totalsComeEveryFewEntriesAndTheLimitSaysAtLeast() {
        var said: [FolderUsage] = []
        var source = Listed(entries: Self.tree())
        let usage = FolderCounting.run(&source, limit: 5, every: 2, cancelled: { false }, progress: { said.append($0) })
        #expect(said.map(\.bytes) == [8192, 8192 + 900_000 + 4096])
        #expect(said.allSatisfy { !$0.done })
        #expect(usage?.limited == true && usage?.done == true && usage?.files == 2 && usage?.folders == 2)
    }

    @Test func aStopEndsItWithNothing() {
        var source = Listed(entries: Self.tree())
        var asked = 0
        let usage = FolderCounting.run(&source, cancelled: { asked += 1; return asked > 3 }, progress: { _ in })
        #expect(usage == nil)
        #expect(source.given == 4, "it stopped at the stop, not at the end")
        let stop = FolderCountStop()
        stop.stop()
        var again = Listed(entries: Self.tree())
        #expect(FolderCounting.run(&again, cancelled: { stop.isStopped }, progress: { _ in }) == nil)
    }

    @Test func anEmptyFolderIsJustItself() {
        var source = Listed(entries: [FolderWalkEntry(top: nil, isFolder: true, bytes: 0, modified: 7)])
        let usage = FolderCounting.run(&source, cancelled: { false }, progress: { _ in })
        #expect(usage == FolderUsage(modified: 7, done: true))
    }

    /// On disk: a link counts as itself (never its target's bytes, never a folder it points at),
    /// a file hard-linked twice inside counts once, and a link or a file isn't a folder to count.
    @Test func theDiskWalkFollowsNoLinkAndCountsAHardLinkOnce() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("kfu-\(UUID().uuidString.prefix(8))").path
        let outside = root + "-outside"
        defer { try? FileManager.default.removeItem(atPath: root); try? FileManager.default.removeItem(atPath: outside) }
        let files = FileManager.default
        try files.createDirectory(atPath: root + "/sub", withIntermediateDirectories: true)
        try files.createDirectory(atPath: outside, withIntermediateDirectories: true)
        try Data(repeating: 1, count: 64 * 1024).write(to: URL(fileURLWithPath: root + "/sub/data.bin"))
        try Data(repeating: 2, count: 8 * 1024 * 1024).write(to: URL(fileURLWithPath: outside + "/big.bin"))
        try files.createSymbolicLink(atPath: root + "/big", withDestinationPath: outside + "/big.bin")
        try files.createSymbolicLink(atPath: root + "/there", withDestinationPath: outside)
        try files.linkItem(atPath: root + "/sub/data.bin", toPath: root + "/again.bin")
        let usage = try #require(FolderCounting.disk(root, cancelled: { false }, progress: { _ in }))
        #expect(usage.done && !usage.limited)
        #expect(usage.files == 3, "data.bin once (either name), and the two links themselves")
        #expect(usage.folders == 1)
        // 64 KB once: not twice for the hard link, nor the 8 MB behind a link.
        #expect(usage.bytes >= 64 * 1024 && usage.bytes < 128 * 1024, "\(usage.bytes)")
        #expect((usage.biggest.first?.bytes ?? 0) >= 64 * 1024 && ["sub", "again.bin"].contains(usage.biggest.first?.name ?? ""))
        #expect(FolderCounting.disk(root + "/big", cancelled: { false }, progress: { _ in }) == nil)
        #expect(FolderCounting.disk(root + "/there", cancelled: { false }, progress: { _ in }) == nil)
        #expect(FolderCounting.disk(root + "/gone", cancelled: { false }, progress: { _ in }) == nil)
    }
}
