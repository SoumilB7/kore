import AppKit
import Foundation

@MainActor
package enum ScrollLog {
    static let path = ProcessInfo.processInfo.environment["KORE_SCROLL_LOG"].flatMap { $0.isEmpty ? nil : $0 }
    package static let on = path != nil
    private static var handle: FileHandle?
    private static var began: CFTimeInterval?
    private static var buffer = ""

    package static func flushNow() {
        guard on else { return }
        flush()
    }

    package static func write(_ event: String, _ fields: @autoclosure () -> String = "") {
        guard on else { return }
        let now = CACurrentMediaTime()
        let start = began ?? now
        began = start
        let text = fields()
        buffer += String(format: "%.3f ", now - start) + event + (text.isEmpty ? "" : " " + text) + "\n"
        if buffer.utf8.count > 16_384 { flush() } else { scheduleFlush() }
    }

    private static var flushScheduled = false

    private static func scheduleFlush() {
        guard !flushScheduled else { return }
        flushScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            MainActor.assumeIsolated {
                flushScheduled = false
                flush()
            }
        }
    }

    static func flush() {
        guard on, !buffer.isEmpty, let path else { return }
        if handle == nil {
            if !FileManager.default.fileExists(atPath: path) { FileManager.default.createFile(atPath: path, contents: nil) }
            handle = FileHandle(forWritingAtPath: path)
            handle?.seekToEndOfFile()
        }
        handle?.write(Data(buffer.utf8))
        buffer = ""
    }

    static func n(_ v: CGFloat) -> String { String(Int(v.rounded())) }
    static func d(_ v: CGFloat) -> String { (v >= 0 ? "+" : "") + String(Int(v.rounded())) }
}
