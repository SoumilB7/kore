import AppKit
import Foundation
import KoreCore
import Testing
import src

@testable import KoreUI

/// A sparse file of `size` bytes (no disk used) with `head` at its start, in a folder of its own.
private func sparseFile(_ name: String, size: Int64 = 3 << 30, head: Data = Data("a line of text\n".utf8)) throws -> URL {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("kore-big-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let url = folder.appendingPathComponent(name)
    FileManager.default.createFile(atPath: url.path, contents: head)
    let handle = try FileHandle(forWritingTo: url)
    try handle.truncate(atOffset: UInt64(size))
    try handle.close()
    return url
}

private func footprintPeak() -> UInt64 {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
        $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
    }
    return result == KERN_SUCCESS ? UInt64(info.ledger_phys_footprint_peak) : 0
}

/// The rise of this process's peak footprint across `work`.
@MainActor private func peakRise<T>(_ work: () async throws -> T) async rethrows -> (T, UInt64) {
    let before = footprintPeak()
    let value = try await work()
    let after = footprintPeak()
    return (value, after > before ? after - before : 0)
}

/// Well under the file's 3 GB, whatever else the process holds meanwhile.
private let flat: UInt64 = 100 << 20

private func until(_ check: @MainActor () -> Bool) async throws {
    let end = ContinuousClock.now + .seconds(20)
    while !(await check()) {
        guard ContinuousClock.now < end else { throw CancellationError() }
        try await Task.sleep(for: .milliseconds(5))
    }
}

private final class Worst: @unchecked Sendable {
    let lock = NSLock()
    var value = 0.0
}

/// Pings the main thread every 10 ms from its own queue, keeping the longest wait in `worst`.
private nonisolated func pinger(_ worst: Worst) -> DispatchSourceTimer {
    let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "kore.stall-probe", qos: .userInteractive))
    timer.schedule(deadline: .now(), repeating: .milliseconds(10))
    timer.setEventHandler { @Sendable in
        let sent = CACurrentMediaTime()
        DispatchQueue.main.async { @Sendable in
            let wait = CACurrentMediaTime() - sent
            worst.lock.withLock { worst.value = max(worst.value, wait) }
        }
    }
    timer.resume()
    return timer
}

/// The main thread's longest wait for a ping sent every 10 ms from another queue while `work` runs.
@MainActor private func mainStall(_ work: () async throws -> Void) async rethrows -> Double {
    let worst = Worst()
    let timer = pinger(worst)
    defer { timer.cancel() }
    try await work()
    return worst.lock.withLock { worst.value }
}

/// The app's paths to a file it didn't write keep a 3 GB file out of memory: the editor, Open
/// Anyway, pictures, attachments, an edit's approval card.
@MainActor @Suite("a multi-GB file in the app", .serialized)
struct BigFileUITests {
    @Test func theEditorShowsTooLargeAndOpenAnywayItsStartOnly() async throws {
        let url = try sparseFile("weights.txt", head: Data(String(repeating: "0.5 1.0\n", count: (17 << 20) / 8).utf8))
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let document = FileDocument(url: url, autoSave: FileAutoSave(defaults: nil, pause: { _ in }))
        let (_, rise) = try await peakRise {
            document.load()
            try await until { document.loaded }
        }
        #expect(document.file.content == .tooLarge(3 << 30))
        #expect(rise < flat)
        // Its first 16 MB as read-only text: its String and the editor's storage, not 3 GB.
        var stall = 0.0
        let (_, opened) = try await peakRise {
            stall = try await mainStall {
                document.openAnyway()
                try await until { document.isText }
            }
        }
        #expect(document.readOnly)
        #expect(document.storage.length == 16 << 20)
        #expect(opened < 300 << 20)
        // Its 16 MB of lines are worked out off the main thread with the text: setting them in
        // the editor's storage is all the main thread does.
        print("BIGFILE Open Anyway 16 MB: main thread's longest wait \(Int(stall * 1000)) ms")
        #expect(stall < 0.25)
        document.closeAutoSave()
    }

    /// Open Anyway shows no further than the text view lays out at once: a model's weights after
    /// a text header, or one line minified to megabytes, held the main thread 12 s.
    @Test func openAnywayStopsAtBinaryAndAtALongLine() {
        let text = Data("a: 1\nb: 2\n".utf8)
        #expect(FileDocument.showable(text + Data(count: 1 << 20)) == text)
        let long = Data("short\n".utf8) + Data(repeating: UInt8(ascii: "x"), count: 1 << 20)
        #expect(FileDocument.showable(long).count == 6 + FileDocument.showableLine)
        // Not inside a character: "é" is two bytes, the cut falls between them.
        let accents = Data(repeating: UInt8(ascii: "x"), count: FileDocument.showableLine - 1) + Data("é".utf8)
        #expect(FileDocument.showable(accents).count == FileDocument.showableLine - 1)
        let lines = Data(String(repeating: "0.5 1.0\n", count: 1000).utf8)
        #expect(FileDocument.showable(lines) == lines)
    }

    @Test func aPictureFileIsNotRead() async throws {
        let url = try sparseFile("huge.png", head: Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]))
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let board = NSPasteboard(name: .init("kore-big-file-tests-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        let (results, rise) = await peakRise {
            (ImageEditor.load(url, screen: 4096) == nil, Attachment(url: url).picture == nil, !(await MediaMenu.copyImage(.init(url: url), to: board)))
        }
        #expect(results == (true, true, true))
        #expect(rise < flat)
    }

    @Test func anSVGPastThePageLimitIsNotRead() async throws {
        let url = try sparseFile("huge.svg", head: Data("<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"10\" height=\"10\">".utf8))
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let (read, rise) = await peakRise { SVGFile.read(url) }
        #expect(read == nil)
        #expect(rise < flat)
    }

    @Test func attachmentsGoByPathPastTheirLimits() async throws {
        let text = try sparseFile("log.txt")
        let pdf = try sparseFile("book.pdf", head: Data("%PDF-1.7\n".utf8))
        let picture = try sparseFile("scan.png", head: Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]))
        defer { for url in [text, pdf, picture] { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) } }
        let files = [
            Attachments.File(url: text, name: "log.txt", kind: .text), Attachments.File(url: pdf, name: "book.pdf", kind: .pdf),
            Attachments.File(url: picture, name: "scan.png", kind: .image),
        ]
        let ((content, note, payload), rise) = await peakRise {
            (
                Attachments.claudeContent(text: "look", files: files, folder: text.deletingLastPathComponent()),
                Attachments.fileNote(files[0]), Attachments.imagePayload(picture)
            )
        }
        // None of them inline: each named by its path for the model to open.
        let blocks = content.array ?? []
        #expect(!blocks.contains { $0["type"]?.string == "document" || $0["type"]?.string == "image" })
        #expect(note.hasSuffix("(attached: open it with your tools)"))
        #expect(payload == nil)
        #expect(rise < flat)
    }

    @Test func anEditsApprovalCardDoesNotReadABigFile() async throws {
        let url = try sparseFile("big.txt")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let input: JSONValue = ["file_path": .string(url.path), "old_string": "a line", "new_string": "one line"]
        let (line, rise) = await peakRise { await FileBytes.off { PermissionRequest.editLine(input) } }
        #expect(line == nil && ClaudeTranslator.proposedChange("Edit", input, line: line) != nil)
        #expect(rise < flat)
    }

    /// The card's line is found in the file off the main actor (`ClaudeBackend.locatingEdit`);
    /// building the card reads nothing.
    @Test func anEditsLineIsFoundOffMain() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("kore-edit-\(UUID().uuidString).swift")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data("one\ntwo\nlet x = 1\nfour\n".utf8).write(to: url)
        let input: JSONValue = ["file_path": .string(url.path), "old_string": "let x = 1", "new_string": "let x = 2"]
        #expect(PermissionRequest.editLine(input) == 3)
        #expect(ClaudeTranslator.proposedChange("Edit", input, line: 3)?.hunks.first?.oldStart == 3)
        #expect(ClaudeTranslator.proposedChange("Edit", input)?.hunks.first?.oldStart == 1)
    }

    @Test func aFIFONeverHoldsAThread() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("kore-fifo-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let fifos = (0..<24).map { folder.appendingPathComponent("notes\($0).md") }
        for fifo in fifos { #expect(mkfifo(fifo.path, 0o600) == 0) }
        // As a tab resolves its file (`FileInfo.read`) and the editor reads it, on threads of
        // their own: each must come back, with nothing read.
        let done = DispatchSemaphore(value: 0)
        for fifo in fifos {
            Thread.detachNewThread {
                _ = FileInfo.read(fifo)
                _ = TextFile.readWithBytes(fifo)
                done.signal()
            }
        }
        var back = 0
        for _ in fifos where done.wait(timeout: .now() + 2) == .success { back += 1 }
        #expect(back == fifos.count)
        #expect(FileInfo.read(fifos[0]).head.isEmpty)
    }

    @Test func aLinkCannotCarryAHugePictureIntoADraft() async throws {
        let huge = try sparseFile("huge.bin", head: Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]))
        defer { try? FileManager.default.removeItem(at: huge.deletingLastPathComponent()) }
        let link = huge.deletingLastPathComponent().appendingPathComponent("small.png")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: huge)
        let (draft, rise) = await peakRise {
            DraftClipboard(provider: "claude", text: "look", command: nil, attachments: [Attachment(url: link)]).reading(pictures: [link.path])
        }
        #expect(draft.files.count == 1 && draft.files[0].image == nil)
        #expect(rise < flat)
    }

    @Test func loadingAFiveMegabyteFileLeavesTheMainThreadAtOnce() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("kore-main-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("log.txt")
        try Data(String(repeating: "a line of a log, as an agent appends it\r\n", count: 120_000).utf8).write(to: url)
        let document = FileDocument(url: url, autoSave: FileAutoSave(defaults: nil, pause: { _ in }))
        // The read and decode happen off the main actor: the call itself returns at once.
        let start = ContinuousClock.now
        document.load()
        let held = ContinuousClock.now - start
        try await until { document.loaded }
        #expect(document.isText)
        #expect(held < .milliseconds(15))
        document.closeAutoSave()
    }

    /// The Olmicro stall (0.3.12): a pasted screenshot is read from the pasteboard on the main
    /// thread and nothing more; it's saved, and its chip's picture made, off it.
    @Test func aPastedScreenshotIsNeverDecodedOnTheMainThread() async throws {
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 4000, pixelsHigh: 3000, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
            isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let png = try #require(rep.representation(using: .png, properties: [:]))
        let board = NSPasteboard(name: .init("kore-paste-tests-\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        board.declareTypes([.png], owner: nil)
        board.setData(png, forType: .png)
        var start = ContinuousClock.now
        let pasted = try #require(Attachments.pasted(board))
        let read = ContinuousClock.now - start
        guard case .image(let data) = pasted else { throw CancellationError() }
        #expect(data == png)
        let url = try #require(await pasted.urls()?.first)
        defer { try? FileManager.default.removeItem(at: url) }
        // A PNG is kept as it came: no decode, no encode.
        #expect(try Data(contentsOf: url) == png)
        let attachment = Attachment(url: url)
        start = ContinuousClock.now
        let first = attachment.thumbnail
        let asked = ContinuousClock.now - start
        #expect(first == nil, "made on the main thread")
        #expect(await attachment.readyThumbnail() != nil)
        #expect(attachment.thumbnail != nil)
        #expect(read < .milliseconds(100) && asked < .milliseconds(5))
    }
}
