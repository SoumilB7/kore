import Foundation
import Testing

@testable import KoreCore

/// A sparse file of `size` bytes (no disk used) with `head` at its start, in a folder of its own.
func sparseFile(_ name: String, size: Int64 = 3 << 30, head: Data = Data("a line of text\n".utf8)) throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("kore-big-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let url = folder.appendingPathComponent(name)
    FileManager.default.createFile(atPath: url.path, contents: head)
    let handle = try FileHandle(forWritingTo: url)
    try handle.truncate(atOffset: UInt64(size))
    try handle.close()
    return url
}

/// The rise of this process's peak footprint (the kernel's own figure) across `work`.
func peakRise<T>(_ work: () throws -> T) rethrows -> (T, UInt64) {
    let before = footprintPeak()
    let value = try work()
    let after = footprintPeak()
    return (value, after > before ? after - before : 0)
}

func peakRise<T>(_ work: () async throws -> T) async rethrows -> (T, UInt64) {
    let before = footprintPeak()
    let value = try await work()
    let after = footprintPeak()
    return (value, after > before ? after - before : 0)
}

func footprintPeak() -> UInt64 {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
    }
    return result == KERN_SUCCESS ? UInt64(info.ledger_phys_footprint_peak) : 0
}

/// Flat: well under the file's size (3 GB), whatever else the process holds meanwhile.
let flat: UInt64 = 100 << 20

/// Every path that reads a file Kore didn't write keeps a 3 GB file out of memory (owner,
/// 0.3.12: "any file bigger than a certain amount shouldn't be loaded inside memory").
@Suite("a multi-GB file is never read whole", .serialized)
struct BigFileTests {
    @Test func theEditorSaysTooLargeFromTheSizeAlone() throws {
        let url = try sparseFile("weights.txt")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let ((file, bytes), rise) = peakRise { TextFile.readWithBytes(url) }
        #expect(file.content == .tooLarge(3 << 30))
        #expect(bytes == nil)
        #expect(rise < flat)
    }

    @Test func aFilesHashIsStreamed() throws {
        let url = try sparseFile("model.safetensors", size: 2 << 30)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let (hash, rise) = peakRise { FileRestore.hash(url.path) }
        #expect(hash?.count == 64)
        #expect(rise < flat)
        // The same hash as a whole read gives, on a small file.
        let small = url.deletingLastPathComponent().appendingPathComponent("small.txt")
        try Data("hello\n".utf8).write(to: small)
        #expect(FileRestore.hash(small.path) == FileRestore.sha256(Data("hello\n".utf8)))
    }

    @Test func aPatchWalkedBackDoesNotReadABigFile() throws {
        let url = try sparseFile("big.txt")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let item: JSONValue = [["path": .string(url.path), "kind": ["type": "update"], "diff": "@@ -1 +1 @@\n-old\n+a line of text\n"]]
        let (walked, rise) = peakRise { ReverseDiff.patches([item]) }
        #expect(walked.states[url.path] == .unknown)
        #expect(rise < flat)
    }

    @Test func aSnapshotLeavesABigUntrackedFileOut() async throws {
        let url = try sparseFile("weights.bin")
        let repo = url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: repo) }
        for args in [["init", "-q"], ["-c", "user.name=k", "-c", "user.email=k@k", "commit", "-q", "--allow-empty", "-m", "start"]] {
            #expect(await Git.run(args, in: repo)?.status == 0)
        }
        try Data("note\n".utf8).write(to: repo.appendingPathComponent("note.txt"))
        let (snapshot, rise) = await peakRise { await GitSnapshot.take(repo) }
        let tree = try #require(snapshot).treeId
        let listed = await Git.run(["ls-tree", "-r", "--name-only", tree], in: repo)?.output ?? ""
        #expect(listed.split(separator: "\n") == ["note.txt"])
        #expect(rise < flat)
    }
}
