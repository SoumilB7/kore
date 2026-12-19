import Foundation
@testable import HostClient
import KoreCore
import Testing

@Suite("sync copies converge and partial copies aren't agreed")
@MainActor
struct SyncConvergeTests {
    @Test func aPartialRsyncIsNeverRecordedAsAgreed() {
        #expect(HostSync.copied(0, whole: false) == .done)
        #expect(HostSync.copied(23, whole: false) == .partial && HostSync.copied(24, whole: false) == .partial)
        #expect(HostSync.copied(23, whole: true) == .failed && HostSync.copied(12, whole: false) == .failed)
    }

    @Test func aSameSizeSameSecondEditStillCopies() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ksc-\(UUID().uuidString.prefix(6))")
        defer { try? FileManager.default.removeItem(at: root) }
        let (from, to) = (root.appendingPathComponent("from"), root.appendingPathComponent("to"))
        let when = Date(timeIntervalSince1970: 1_800_000_000)
        for (side, text) in [(from, "true\n"), (to, "fals\n")] {
            try FileManager.default.createDirectory(at: side, withIntermediateDirectories: true)
            try Data(text.utf8).write(to: side.appendingPathComponent("flag.txt"))
            try FileManager.default.setAttributes([.modificationDate: when], ofItemAtPath: side.appendingPathComponent("flag.txt").path)
        }
        let list = root.appendingPathComponent("list.txt")
        try Data("flag.txt\n".utf8).write(to: list)
        let rsync = Process()
        rsync.executableURL = URL(fileURLWithPath: "/usr/bin/rsync")
        rsync.arguments = ["-a"] + HostSync.converge + ["--files-from=" + list.path, from.path + "/", to.path + "/"]
        try rsync.run()
        rsync.waitUntilExit()
        #expect(rsync.terminationStatus == 0)
        #expect(try String(contentsOf: to.appendingPathComponent("flag.txt"), encoding: .utf8) == "true\n", "rsync's size-and-time check alone would skip it")
    }
}
