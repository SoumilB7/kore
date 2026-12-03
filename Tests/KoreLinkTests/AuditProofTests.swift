import Foundation
import KoreCore
import Testing
import src

@testable import KoreHost
@testable import KoreLink
@testable import KoreUI
@testable import LinkProtocol

private func footprintPeak() -> UInt64 {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
    }
    return result == KERN_SUCCESS ? UInt64(info.ledger_phys_footprint_peak) : 0
}

/// The file audit's own inputs (`KORE_AUDIT_POC`: its scratch folder) through Kore's code, each
/// with its time and the rise of the peak footprint: the proof that its findings are fixed. Skipped
/// without the folder.
@MainActor @Suite("the file audit's proofs, fixed", .serialized, .enabled(if: ProcessInfo.processInfo.environment["KORE_AUDIT_POC"] != nil))
struct AuditProofTests {
    let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["KORE_AUDIT_POC"] ?? "/")
    var proj: URL { root.appendingPathComponent("poc-B/proj") }

    private func measure<T>(_ what: String, _ work: () async throws -> T) async rethrows -> (T, Duration, UInt64) {
        let before = footprintPeak()
        let start = ContinuousClock.now
        let value = try await work()
        let took = ContinuousClock.now - start
        let rise = footprintPeak() - before
        print("AUDIT \(what): \(took.formatted(.units(allowed: [.milliseconds]))), peak +\(rise >> 20) MB")
        return (value, took, rise)
    }

    private func until(_ check: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(10)
        while !check() {
            guard ContinuousClock.now < end else { throw CancellationError() }
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    /// H6: Open Anyway on the 1 GB big.log, and the same log as a Codex text attachment.
    @Test func h6OpenAnywayAndCodexNote() async throws {
        let log = proj.appendingPathComponent("big.log")
        let document = FileDocument(url: log, autoSave: FileAutoSave(defaults: nil, pause: { _ in }))
        let (_, held, _) = await measure("H6 load big.log (main-thread part)") { document.load() }
        try await until { document.loaded }
        #expect(document.file.content == .tooLarge(1 << 30))
        let (_, openHeld, opened) = await measure("H6 Open Anyway big.log (main-thread part)") { document.openAnyway() }
        try await until { document.isText }
        // big.log is all NULs: binary from its first byte, so nothing of it is laid out as text.
        print("AUDIT H6 Open Anyway shows \(document.storage.length) bytes of 1 GB of NULs, read-only \(document.readOnly)")
        #expect(document.storage.length == 0 && document.readOnly)
        #expect(held < .milliseconds(15) && openHeld < .milliseconds(15) && opened < 200 << 20)
        document.closeAutoSave()
        let (note, _, rise) = await measure("H6 Codex note for big.log") { Attachments.fileNote(.init(url: log, name: "big.log", kind: .text)) }
        #expect(note.hasSuffix("(attached: open it with your tools)") && rise < 50 << 20)
    }

    /// M5: 24 FIFOs resolved as tabs, then an unrelated detached task still runs at once.
    @Test func m5FIFOsDoNotStarveThePool() async throws {
        let fifos = try FileManager.default.contentsOfDirectory(at: proj.appendingPathComponent("fifos"), includingPropertiesForKeys: nil)
        let renderings = fifos.map { _ in FileRendering() }
        let (_, took, _) = await measure("M5 resolve \(fifos.count) FIFO tabs") {
            await withTaskGroup(of: Void.self) { group in
                for (fifo, rendering) in zip(fifos, renderings) { group.addTask { await rendering.resolve(fifo) } }
            }
        }
        let (_, unrelated, _) = await measure("M5 an unrelated detached task after them") { await Task.detached { 1 }.value }
        #expect(took < .seconds(2) && unrelated < .milliseconds(100))
        for special in ["fifo.md", "zero.md", "rand.json", "pipe.png"] {
            let file = proj.appendingPathComponent(special)
            let (info, took, _) = await measure("M5 FileInfo.read \(special)") { await FileBytes.off { FileInfo.read(file) } }
            #expect(info.head.isEmpty && took < .milliseconds(100))
        }
    }

    /// M6: main5mb's 5 MB CRLF file loaded in the editor: the main actor's share.
    @Test func m6LoadingFiveMegabytesOffMain() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("kore-audit-5mb-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: url) }
        let line = "    let value = compute(index) // comment ü\r\n"
        try String(repeating: line, count: (5 << 20) / line.utf8.count - 1).write(to: url, atomically: false, encoding: .utf8)
        let document = FileDocument(url: url, autoSave: FileAutoSave(defaults: nil, pause: { _ in }))
        let (_, held, _) = await measure("M6 load 5 MB CRLF (main-thread part)") { document.load() }
        try await until { document.loaded }
        #expect(document.isText && held < .milliseconds(15))
        document.closeAutoSave()
    }

    /// M7, M8: a thumb of the 30000² bomb and of the 1 GB log, on a Mac and on a box.
    @Test func m7m8Thumbs() async throws {
        let bomb = root.appendingPathComponent("poc-A/files/bomb-30000.png")
        let (mac, took, rise) = await measure("M7 Mac thumb of bomb-30000.png") { LinkFiles.load(url: bomb, data: nil, image: true, variant: .thumb) }
        let (box, boxTook, boxRise) = await measure("M8 box thumb of bomb-30000.png") { HostBlobs.read(path: bomb.path, bytes: nil, kind: .image, variant: .thumb) }
        let log = proj.appendingPathComponent("big.log")
        let (big, _, bigRise) = await measure("M8 box thumb and full of big.log") {
            [HostBlobs.read(path: log.path, bytes: nil, kind: .image, variant: .thumb), HostBlobs.read(path: log.path, bytes: nil, kind: .image, variant: .full)]
        }
        for read in [mac, box] + big {
            if case .success = read { Issue.record("an answer went out") }
        }
        #expect(took < .milliseconds(100) && boxTook < .milliseconds(100) && rise < 30 << 20 && boxRise < 30 << 20 && bigRise < 30 << 20)
    }

    /// M11: small-looking.png, a link to the 1 GB log, under the 12 MB and 32 MB caps.
    @Test func m11LinksDoNotPassTheCaps() async throws {
        let link = proj.appendingPathComponent("small-looking.png")
        let (reads, _, rise) = await measure("M11 small-looking.png under 12 MB and 32 MB") {
            (FileBytes.whole(link, cap: LinkUploads.maxSize), DraftClipboard(provider: "claude", text: "", command: nil, attachments: [Attachment(url: link)]).reading(pictures: [link.path]))
        }
        #expect(reads.0 == .failure(.tooLarge(1 << 30)) && reads.1.files.first?.image == nil && rise < 30 << 20)
    }

    /// M12: the 1 GB log attached to a Claude chat, and hashed for file history.
    @Test func m12AttachmentsAndHistory() async throws {
        let log = proj.appendingPathComponent("big.log")
        let (content, _, rise) = await measure("M12 Claude content with big.log") {
            Attachments.claudeContent(text: "x", files: [.init(url: log, name: "big.log", kind: .text)], folder: proj)
        }
        #expect(!(content.array ?? []).contains { $0["type"]?.string == "document" } && rise < 30 << 20)
        let (hash, _, hashRise) = await measure("M12 file-history hash of big.log (streamed)") { await FileBytes.off { FileRestore.hash(log.path) } }
        #expect(hash != nil && hashRise < 30 << 20)
    }
}
