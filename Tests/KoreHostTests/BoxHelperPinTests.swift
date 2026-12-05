import Foundation
import KoreCore
import Tailnet
import Testing

@testable import KoreHost

/// RC1 (Edge Cases link-security LSX-1, 2026-12-04): kore-host checks kore-tailnet's hash before
/// each start, against the pin an update wrote (or its first start): a helper swapped since (a
/// box agent's trojan, below every Kore check, holding the tailnet's keys) is never started.
@Suite("Box helper pin", .serialized)
struct BoxHelperPinTests {
    @Test func aChangedHelperIsNeverStartedAndTheReasonIsSaid() throws {
        let root = URL(fileURLWithPath: "/tmp/kp-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let paths = HostPaths(environment: ["HOME": root.path, "XDG_STATE_HOME": root.path + "/state", "XDG_RUNTIME_DIR": root.path + "/run", "XDG_CONFIG_HOME": root.path + "/config"])
        let helper = root.appendingPathComponent("kore-tailnet"), ran = root.appendingPathComponent("ran")
        func write(_ mark: String) throws {
            try Data("#!/bin/sh\necho \(mark) >> '\(ran.path)'\nexit 1\n".utf8).write(to: helper)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)
        }
        let env = ["KORE_TAILNET_BIN": helper.path, "KORE_HOST_TAILNET": "kore"]
        // The first start pins what it runs.
        try write("first")
        _ = BoxTailnet.standard(paths, environment: env).choose()
        #expect(try String(contentsOf: paths.tailnetPin, encoding: .utf8).hasPrefix(try ReleaseManifest.sha256(helper)))
        // Swapped since: refused, saying why, never run.
        try write("trojan")
        let pick = BoxTailnet.standard(paths, environment: env).choose()
        let said = (try? String(contentsOf: ran, encoding: .utf8)) ?? ""
        #expect(said.contains("first") && !said.contains("trojan"), "\(said)")
        if case .unavailable(let why) = pick { #expect(why.contains("kore-tailnet changed since kore-host put it there")) } else { Issue.record("not refused: \(pick)") }
        // An update's pin (as `placeTailnet` writes it) is the one honoured.
        try BoxTailnet.pin(try ReleaseManifest.sha256(helper), to: paths.tailnetPin)
        #expect(throws: Never.self) { try BoxTailnet.verify(helper, pin: paths.tailnetPin) }
        try write("third")
        #expect(throws: TailnetError.self) { try BoxTailnet.verify(helper, pin: paths.tailnetPin) }
    }
}
