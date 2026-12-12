import Foundation
import KoreCore

Disclaim.execIfAsked()

let environment = ProcessInfo.processInfo.environment

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("kore-fake-cli: \(message)\n".utf8))
    exit(2)
}

guard let cli = environment["KORE_FAKE_AS"], let cassettePath = environment["KORE_FAKE_CASSETTE"] else {
    fail("set KORE_FAKE_AS (claude or codex) and KORE_FAKE_CASSETTE")
}
let cassette: Cassette
do { cassette = try Cassette(contentsOf: URL(fileURLWithPath: cassettePath)) } catch { fail("can't read \(cassettePath): \(error)") }
let paths = CassettePaths(
    work: URL(fileURLWithPath: FileManager.default.currentDirectoryPath),
    codexHome: environment["CODEX_HOME"].map { URL(fileURLWithPath: $0) })
let pace = Double(environment["KORE_FAKE_PACE"] ?? "") ?? 0
let arguments = Array(CommandLine.arguments.dropFirst())

let sameCLI = cassette.processes.filter { ($0.cli ?? cli) == cli }
let candidates = sameCLI.filter { FakeMatch.sameArguments($0.args.map(paths.restore), arguments) }
let claims = Claims(path: environment["KORE_FAKE_CLAIMS"])
guard let first = claims.take(from: candidates.map(\.index)), var process = candidates.first(where: { $0.index == first }) else {
    fail("no \(cli) process left in \(cassettePath) started with \(arguments) (recorded: \(sameCLI.map(\.args)))")
}

let input = LineQueue()
Thread.detachNewThread {
    var splitter = LineSplitter()
    while true {
        let data = FileHandle.standardInput.availableData
        if data.isEmpty { break }
        for line in splitter.feed(data) { input.push(String(decoding: line, as: UTF8.self)) }
    }
    if let last = splitter.finish() { input.push(String(decoding: last, as: UTF8.self)) }
    input.close()
}

func alternative(at position: Int, for live: String) -> Cassette.Process? {
    let played = process.lines[..<position]
    return candidates.first { other in
        other.index != process.index && other.lines.count > position
            && zip(other.lines[..<position], played).allSatisfy { $0.dir == $1.dir && $0.text == $1.text }
            && other.lines[position...].prefix { $0.dir == .in }.contains {
                FakeMatch.matches(recorded: paths.restore($0.text), live: live)
            }
            && claims.move(from: process.index, to: other.index)
    }
}

var ids = IdMap()
let start = Date()
var position = 0

while position < process.lines.count {
    let line = process.lines[position]
    switch line.dir {
    case .out, .err:
        if pace > 0 {
            let wait = line.t * pace - Date().timeIntervalSince(start)
            if wait > 0 { Thread.sleep(forTimeInterval: wait) }
        }
        let handle = line.dir == .out ? FileHandle.standardOutput : FileHandle.standardError
        handle.write(Data((ids.rewrite(paths.restore(line.text)) + "\n").utf8))
        position += 1
    case .exit:
        exit(line.status ?? 0)
    case .in:
        var expected = Array(process.lines[position...].prefix { $0.dir == .in })
        let run = expected.count
        while !expected.isEmpty {
            guard let live = input.pop() else { exit(0) }
            if let hit = expected.firstIndex(where: { FakeMatch.matches(recorded: paths.restore($0.text), live: live) }) {
                ids.learn(recorded: paths.restore(expected[hit].text), live: live)
                expected.remove(at: hit)
            } else if expected.count == run, let other = alternative(at: position, for: live) {
                process = other
                expected = Array(process.lines[position...].prefix { $0.dir == .in })
                let hit = expected.firstIndex { FakeMatch.matches(recorded: paths.restore($0.text), live: live) }!
                ids.learn(recorded: paths.restore(expected[hit].text), live: live)
                expected.remove(at: hit)
            } else if let answer = FakeMatch.unrecordedAnswer(live) {
                FileHandle.standardOutput.write(Data((answer + "\n").utf8))
            } else {
                fail(
                    "\(cassettePath), process \(process.index), line \(position + 1): Kore sent "
                        + "[\(FakeMatch.signature(of: live))]; the cassette expects "
                        + "\(expected.map { "[\(FakeMatch.signature(of: paths.restore($0.text)))]" }). Kore's line: \(live.prefix(400))")
            }
        }
        position += run
    }
}
while input.pop() != nil {}
exit(0)
