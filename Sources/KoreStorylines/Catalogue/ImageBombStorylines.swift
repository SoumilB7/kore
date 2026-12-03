import AppKit
import Compression
import Darwin
import Foundation
import KoreUI

// Decompression bombs (file audit H5): a 389 KB PNG that says 20000 × 20000. Opened in an image
// tab, zoomed in, and shown in a Markdown preview, with the process's peak footprint sampled
// throughout; then the cost of what must not get slower: opening an image tab and scrolling a
// Markdown file full of pictures. Nothing here names the new decoding, so the same steps measure
// the code it replaced. The numbers go to `ImageBomb.nav.notes`.

enum ImageBombFixture {
    static let bomb = "pics/bomb.png"
    static let bombSide = 20000
    static let photos = (1...12).map { "pics/photo\($0).png" }

    /// A grey PNG of `side` × `side` zero pixels: each row a filter byte and zeros, deflated as a
    /// stream (so writing it never holds the pixels), in one IDAT.
    static func bombPNG(side: Int) throws -> Data {
        var png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        var header = Data()
        header.append(be32(UInt32(side)))
        header.append(be32(UInt32(side)))
        header.append(contentsOf: [8, 0, 0, 0, 0])
        png.append(chunk("IHDR", header))
        let row = Data(count: side + 1)
        var deflated = Data([0x78, 0x9C])
        let stream = UnsafeMutablePointer<compression_stream>.allocate(capacity: 1)
        defer { stream.deallocate() }
        guard compression_stream_init(stream, COMPRESSION_STREAM_ENCODE, COMPRESSION_ZLIB) == COMPRESSION_STATUS_OK else {
            throw StoryFailure.other("can't deflate")
        }
        defer { compression_stream_destroy(stream) }
        let out = UnsafeMutablePointer<UInt8>.allocate(capacity: 1 << 16)
        defer { out.deallocate() }
        try row.withUnsafeBytes { raw in
            let base = raw.bindMemory(to: UInt8.self).baseAddress!
            for y in 0..<side {
                stream.pointee.src_ptr = base
                stream.pointee.src_size = row.count
                let last = y == side - 1
                repeat {
                    stream.pointee.dst_ptr = out
                    stream.pointee.dst_size = 1 << 16
                    let status = compression_stream_process(stream, last ? Int32(COMPRESSION_STREAM_FINALIZE.rawValue) : 0)
                    guard status != COMPRESSION_STATUS_ERROR else { throw StoryFailure.other("deflate failed") }
                    deflated.append(out, count: (1 << 16) - stream.pointee.dst_size)
                    if last && status == COMPRESSION_STATUS_END { break }
                } while stream.pointee.src_size > 0 || (last && stream.pointee.dst_size == 0)
            }
        }
        // Adler-32 of all-zero rows: a stays 1, b counts the bytes.
        let total = UInt64(side) * UInt64(side + 1)
        deflated.append(be32(UInt32(total % 65521) << 16 | 1))
        png.append(chunk("IDAT", deflated))
        png.append(chunk("IEND", Data()))
        return png
    }

    /// A 2400 × 1600 picture with some detail, as a PNG: what a README's screenshots weigh.
    static func photo(_ n: Int) -> Data {
        let size = NSSize(width: 2400, height: 1600)
        let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height), bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSGradient(starting: NSColor(hue: CGFloat(n) / 12, saturation: 0.6, brightness: 0.9, alpha: 1), ending: .black)?
            .draw(in: NSRect(origin: .zero, size: size), angle: CGFloat(n * 30))
        for i in 0..<400 {
            NSColor(hue: CGFloat((i * 37 + n) % 100) / 100, saturation: 0.7, brightness: 0.8, alpha: 0.6).setFill()
            NSBezierPath(ovalIn: NSRect(x: (i * 97 + n * 13) % 2400, y: (i * 53 + n * 7) % 1600, width: 40 + i % 90, height: 30 + i % 70)).fill()
        }
        NSGraphicsContext.restoreGraphicsState()
        return rep.representation(using: .png, properties: [:])!
    }

    static let photosMarkdown = "# Screenshots\n\n" + (1...12).map { "## Shot \($0)\n\nSome words about shot \($0), then the picture.\n\n![shot \($0)](pics/photo\($0).png)\n" }.joined(separator: "\n")
    static let bombMarkdown = "# A README\n\nIt embeds a picture.\n\n![bomb](pics/bomb.png)\n"

    private static func be32(_ v: UInt32) -> Data { Data([UInt8(v >> 24), UInt8(v >> 16 & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)]) }

    private static func chunk(_ type: String, _ data: Data) -> Data {
        let body = Data(type.utf8) + data
        return be32(UInt32(data.count)) + body + be32(crc32(body))
    }

    private static let table: [UInt32] = (0..<256).map { n in
        (0..<8).reduce(UInt32(n)) { c, _ in c & 1 == 1 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
    }

    private static func crc32(_ data: Data) -> UInt32 {
        ~data.reduce(UInt32.max) { table[Int(($0 ^ UInt32($1)) & 0xFF)] ^ ($0 >> 8) }
    }
}

/// The process's footprint (what Activity Monitor shows as Memory), sampled every 2 ms on its
/// own thread while something runs: its peak.
final class FootprintPeak: @unchecked Sendable {
    private let lock = NSLock()
    private var peak: UInt64 = 0
    private var running = true

    static func now() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : 0
    }

    init() {
        let thread = Thread { [self] in
            while lock.withLock({ running }) {
                let now = Self.now()
                lock.withLock { peak = max(peak, now) }
                usleep(2000)
            }
        }
        thread.start()
    }

    func stop() -> UInt64 {
        lock.withLock {
            running = false
            return max(peak, Self.now())
        }
    }

    static func mb(_ bytes: UInt64) -> String { "\(bytes / 1_048_576) MB" }
}

final class ImageBomb: FilesStoryline {
    override class var tags: Set<Tag> { [.files, "bench"] }
    override class var variants: [Variant] { [.claude] }
    override class var files: [(path: String, text: String)] {
        [("photos.md", ImageBombFixture.photosMarkdown), ("bomb.md", ImageBombFixture.bombMarkdown)]
    }

    private final class Notes {
        var lines: [String] = []
        var peak: FootprintPeak?
        var base: UInt64 = 0
    }

    private static func notes(_ story: StoryContext) -> Notes { story.stash(Notes.self) { Notes() } }

    /// Starts sampling before `label`'s steps.
    private static func begin(_ label: String) -> any Step {
        Do("Sample the footprint: \(label)") { story in
            let notes = notes(story)
            notes.base = FootprintPeak.now()
            notes.peak = FootprintPeak()
        }
    }

    /// Ends it, `settle` later, and notes the peak over where it started.
    private static func end(_ label: String, settle: Duration = .seconds(3)) -> any Step {
        Later("Note the footprint: \(label)") { story in
            try await Task.sleep(for: settle)
            let notes = notes(story)
            guard let peak = notes.peak?.stop() else { return }
            notes.lines.append("\(label): peak \(FootprintPeak.mb(peak)), \(FootprintPeak.mb(peak > notes.base ? peak - notes.base : 0)) over \(FootprintPeak.mb(notes.base)) before")
        }
    }

    private static func loaded(_ story: StoryContext) -> Bool { !(story.app.workspace?.storyRendererFacts ?? []).isEmpty }

    override func steps() -> [any Step] {
        var steps = super.steps()
        steps.insert(Do("Write the bomb and twelve pictures") { story in
            let pics = story.folder.appendingPathComponent("pics")
            try FileManager.default.createDirectory(at: pics, withIntermediateDirectories: true)
            try ImageBombFixture.bombPNG(side: ImageBombFixture.bombSide).write(to: story.folder.appendingPathComponent(ImageBombFixture.bomb))
            for (n, path) in ImageBombFixture.photos.enumerated() { try ImageBombFixture.photo(n + 1).write(to: story.folder.appendingPathComponent(path)) }
            let size = (try? story.folder.appendingPathComponent(ImageBombFixture.bomb).resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            Self.notes(story).lines.append("bomb.png: \(ImageBombFixture.bombSide) × \(ImageBombFixture.bombSide), \(size / 1024) KB")
        }, at: 1)
        steps += [
            WaitIdle(),
            // Opening a picture in a tab: the time until it's drawn, three times.
            Later("Open three pictures in tabs, timed") { story in
                guard let workspace = story.app.workspace else { throw StoryFailure.modelMissing("the workspace") }
                var times: [String] = []
                for path in ImageBombFixture.photos.prefix(3) {
                    let opened = await DevNavProbe.open(workspace, ready: { workspace.storyActiveRenderer == "image" && Self.loaded(story) }) {
                        workspace.storyOpenFile(path)
                    }
                    times.append(opened.map { String(format: "%.1f ms (worst frame %.1f)", $0.ms, $0.worst) } ?? "never settled")
                    try await story.idle()
                }
                Self.notes(story).lines.append("open a 2400×1600 picture tab: " + times.joined(separator: ", "))
            },
            Self.begin("bomb in an image tab"),
            Do("Open the bomb in a tab") { story in story.app.workspace?.storyOpenFile(ImageBombFixture.bomb) },
            Until("the bomb's tab drawn", timeout: .seconds(60)) { story in story.app.workspace?.storyActiveRenderer == "image" && Self.loaded(story) },
            Self.end("bomb in an image tab, fitted"),
            Self.begin("bomb zoomed in 14 steps"),
        ]
        for _ in 0..<14 { steps += [Key(.cmd("="))] }
        steps += [
            Self.end("bomb zoomed in 14 steps", settle: .seconds(6)),
            Self.begin("bomb in a Markdown preview"),
            Do("Open bomb.md") { story in story.app.workspace?.storyOpenFile("bomb.md") },
            Until("the preview shown", timeout: .seconds(60)) { story in story.app.workspace?.storyActiveRenderer == "markdown" },
            Self.end("bomb in a Markdown preview", settle: .seconds(6)),
            Later("Open and scroll photos.md, timed") { story in
                guard let workspace = story.app.workspace else { throw StoryFailure.modelMissing("the workspace") }
                let opened = await DevNavProbe.open(workspace, ready: {
                    workspace.storyActiveRenderer == "markdown" && (DevNavProbe.scrollPlace(workspace)?.height ?? 0) > 3000
                }) {
                    workspace.storyOpenFile("photos.md")
                }
                try await story.idle()
                try await Task.sleep(for: .seconds(2))
                let notes = Self.notes(story)
                notes.lines.append("open photos.md (12 pictures): " + (opened.map { String(format: "%.1f ms, worst frame %.1f ms", $0.ms, $0.worst) } ?? "never settled"))
                for round in 1...3 {
                    let s = await DevNavProbe.scroll(workspace, speed: 3000)
                    try await story.idle()
                    notes.lines.append(String(format: "scroll photos.md %d: %d px, frames %d, over 33 ms %d, p95 %.1f ms, worst %.1f ms", round, Int(s.px), s.frames, s.over33, s.p95, s.worst))
                }
                let text = notes.lines.map { "\(story.name) \($0)" }.joined(separator: "\n") + "\n"
                print(text, terminator: "")
                try text.write(to: story.outputs.appendingPathComponent("\(story.name).nav.notes"), atomically: true, encoding: .utf8)
            },
        ]
        return steps
    }
}

/// `Do`, for a body that waits.
private struct Later: Step {
    let label: String
    let body: @MainActor (StoryContext) async throws -> Void
    var timeout: Duration? { .seconds(240) }

    init(_ label: String, _ body: @escaping @MainActor (StoryContext) async throws -> Void) {
        self.label = label
        self.body = body
    }

    @MainActor func run(_ story: StoryContext) async throws { try await body(story) }
}
