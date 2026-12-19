import Foundation

package enum SyncProcess {
    package struct Output: Sendable {
        package var status: Int32
        package var out: String
        package var err: String
        static let stopped = Output(status: -1, out: "", err: "sync stopped")
        package var said: String {
            (err + "\n" + out).split(whereSeparator: \.isNewline).last.map(String.init) ?? "exit \(status)"
        }
    }

    package static func run(_ executable: String, _ arguments: [String], input: Data? = nil, low: Bool = false, environment: [String: String]? = nil) async -> Output {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("kore-sync-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let outURL = scratch.appendingPathComponent("out"), errURL = scratch.appendingPathComponent("err"), inURL = scratch.appendingPathComponent("in")
        FileManager.default.createFile(atPath: outURL.path, contents: nil)
        FileManager.default.createFile(atPath: errURL.path, contents: nil)
        FileManager.default.createFile(atPath: inURL.path, contents: input ?? Data())
        guard let out = try? FileHandle(forWritingTo: outURL), let err = try? FileHandle(forWritingTo: errURL),
            let stdin = try? FileHandle(forReadingFrom: inURL)
        else { return Output(status: -1, out: "", err: "couldn't open a scratch file") }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let environment { process.environment = ProcessInfo.processInfo.environment.merging(environment) { _, new in new } }
        process.qualityOfService = low ? .utility : .userInitiated
        process.standardOutput = out
        process.standardError = err
        process.standardInput = stdin
        let running = Running(process)
        let status: Int32 = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
                do {
                    try process.run()
                    running.started()
                } catch {
                    process.terminationHandler = nil
                    continuation.resume(returning: -1)
                }
            }
        } onCancel: {
            running.cancel()
        }
        for handle in [out, err, stdin] { try? handle.close() }
        func text(_ url: URL) -> String { (try? Data(contentsOf: url)).map { String(decoding: $0, as: UTF8.self) } ?? "" }
        return Output(status: status, out: text(outURL), err: text(errURL))
    }

    private final class Running: @unchecked Sendable {
        private let process: Process
        private let lock = NSLock()
        private var cancelled = false
        private var running = false

        init(_ process: Process) { self.process = process }

        func started() {
            let stop = lock.withLock {
                running = true
                return cancelled
            }
            if stop { process.terminate() }
        }

        func cancel() {
            let stop = lock.withLock {
                cancelled = true
                return running
            }
            if stop { process.terminate() }
        }
    }
}

struct SyncPace: Sendable, Equatable {
    static let share = 0.5
    static let floor = 256
    static let start = 512
    static let sample: Double = 1_048_576
    static let bound = 0.8
    static let probe = 1.25
    private(set) var link = Double(start * 1024) / share

    var limit: Int { max(Self.floor, Int(link * Self.share / 1024)) }

    func arguments(catchingUp: Bool) -> [String] {
        catchingUp ? ["--stats", "--bwlimit=\(limit)"] : ["--stats"]
    }

    mutating func heard(_ out: String, limited: Bool) {
        for line in out.split(whereSeparator: \.isNewline) where line.hasPrefix("sent ") {
            let words = line.split(separator: " ").map { $0.replacingOccurrences(of: ",", with: "") }
            guard words.count > 6, let sent = Double(words[1]), let received = Double(words[4]), let rate = Double(words[6]), sent + received >= Self.sample else { continue }
            link = limited && rate >= Self.bound * Double(limit * 1024) ? link * Self.probe : rate
        }
    }

    func wait(for bytes: Int) -> Duration { .seconds(Double(bytes) / Double(limit * 1024)) }

    static func withoutStats(_ out: String) -> String {
        out.split(separator: "\n", omittingEmptySubsequences: false).filter { line in
            !(line.hasPrefix("sent ") || line.hasPrefix("total size is") || line.hasPrefix("Number of ") || line.hasPrefix("Total ") || line.hasPrefix("Literal data")
                || line.hasPrefix("Matched data") || line.hasPrefix("File list ") || line.hasPrefix("Total bytes"))
        }.joined(separator: "\n")
    }
}
