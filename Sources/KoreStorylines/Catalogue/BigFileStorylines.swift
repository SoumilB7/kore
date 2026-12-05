import AppKit
import Foundation
import KoreUI

// A file far past what Kore holds in memory (owner, 0.3.12: "any file bigger than a certain amount
// shouldn't be loaded inside memory"): 5 GB, sparse, so it costs no disk.

/// Two 5 GB files open at once without the interface stalling: a text one in its too-large
/// state, a model's weights in the hex view (read a page at a time). Open Anyway shows the text
/// file's first 16 MB, read-only, without a stall either. The app's memory stays flat throughout.
final class BigFileOpensAtOnce: FilesStoryline {
    override class var tags: Set<Tag> { [.files, .gate] }
    override class var variants: [Variant] { [.claude] }
    override class var files: [(path: String, text: String)] { [("notes.txt", "small\n")] }

    static let size: Int64 = 5 << 30
    static let probe = BigFileProbe()

    override func steps() -> [any Step] {
        [
            WriteFiles(Self.files),
            Do("Make weights.txt (17 MB of lines at its start) and model.safetensors, 5 GB each, sparse") { story in
                let text = Data(String(repeating: "0.125 0.25 0.5 1.0\n", count: (17 << 20) / 19).utf8)
                for (name, head) in [("weights.txt", text), ("model.safetensors", Data([8, 0, 0, 0, 0, 0, 0, 0]) + Data("{}".utf8))] {
                    let url = story.folder.appendingPathComponent(name)
                    FileManager.default.createFile(atPath: url.path, contents: head)
                    let handle = try FileHandle(forWritingTo: url)
                    try handle.truncate(atOffset: UInt64(Self.size))
                    try handle.close()
                }
            },
            OpenFolder(),
            Do("Watch the main thread and the app's memory") { _ in Self.probe.start() },
        ] + FileTabState.open("weights.txt") + [
            Expect("weights.txt in its too-large state", found: { $0.app.workspace?.storyActiveFileState }) {
                $0.app.workspace?.storyActiveFileState == "too large: \(Self.size)"
            },
        ] + FileTabState.open("model.safetensors") + [
            Expect("model.safetensors in the hex view", found: { $0.app.workspace?.storyActiveRenderer ?? "no renderer" }) {
                $0.app.workspace?.storyActiveRenderer == "hex"
            },
            Do("Stop watching the main thread") { _ in Self.probe.stopStalls() },
            Expect("no stall opening them: the main thread answered within 250 ms", found: { _ in Self.probe.worstText }) { _ in
                Self.probe.worst < 0.25
            },
        ] + FileTabState.open("weights.txt") + [
            Do("Watch the main thread again") { _ in Self.probe.start(memory: false) },
            Do("Open Anyway") { $0.app.workspace?.storyOpenAnyway() },
            Expect("its first 16 MB, read-only", found: { $0.app.workspace?.storyActiveFileState }) {
                $0.app.workspace?.storyActiveFileState?.hasSuffix("read-only, the first \(16 << 20) bytes") == true
            },
            Do("Stop watching the main thread") { _ in Self.probe.stopStalls() },
            Expect("no stall showing them: the main thread answered within 250 ms", found: { _ in Self.probe.worstText }) { _ in
                Self.probe.worst < 0.25
            },
            Expect("the app's memory flat: its peak rose less than 400 MB", found: { _ in Self.probe.riseText }) { _ in
                Self.probe.rise < 400 << 20
            },
        ]
    }
}

/// The main thread's longest wait for a ping sent every 20 ms from another queue, and the rise of
/// the app's peak footprint (the kernel's own figure) since `start`.
final class BigFileProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var timer: DispatchSourceTimer?
    private var worstWait: Double = 0
    private var peakAtStart: UInt64 = 0

    var worst: Double { lock.withLock { worstWait } }
    var worstText: String { "longest wait \(Int(worst * 1000)) ms" }
    var rise: UInt64 {
        let now = Self.peak()
        return now > peakAtStart ? now - peakAtStart : 0
    }
    var riseText: String { "peak rose \(rise >> 20) MB" }

    /// Watches from now; `memory`: the peak's rise counts from now too.
    func start(memory: Bool = true) {
        lock.withLock { worstWait = 0 }
        if memory { peakAtStart = Self.peak() }
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "kore.big-file-probe", qos: .userInteractive))
        timer.schedule(deadline: .now(), repeating: .milliseconds(20))
        timer.setEventHandler { [weak self] in
            let sent = CACurrentMediaTime()
            DispatchQueue.main.async { self?.answered(CACurrentMediaTime() - sent) }
        }
        timer.resume()
        self.timer = timer
    }

    private func answered(_ wait: Double) { lock.withLock { worstWait = max(worstWait, wait) } }

    func stopStalls() {
        timer?.cancel()
        timer = nil
    }

    static func peak() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
        }
        return result == KERN_SUCCESS ? UInt64(info.ledger_phys_footprint_peak) : 0
    }
}
