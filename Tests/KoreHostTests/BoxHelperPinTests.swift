import Foundation
import KoreCore
import Tailnet
import Testing

@testable import KoreHost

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
        try write("first")
        _ = BoxTailnet.standard(paths, environment: env).choose()
        #expect(try String(contentsOf: paths.tailnetPin, encoding: .utf8).hasPrefix(try ReleaseManifest.sha256(helper)))
        try write("trojan")
        let pick = BoxTailnet.standard(paths, environment: env).choose()
        let said = (try? String(contentsOf: ran, encoding: .utf8)) ?? ""
        #expect(said.contains("first") && !said.contains("trojan"), "\(said)")
        if case .unavailable(let why) = pick { #expect(why.contains("kore-tailnet changed since kore-host put it there")) } else { Issue.record("not refused: \(pick)") }
        try BoxTailnet.pin(try ReleaseManifest.sha256(helper), to: paths.tailnetPin)
        #expect(throws: Never.self) { try BoxTailnet.verify(helper, pin: paths.tailnetPin) }
        try write("third")
        #expect(throws: TailnetError.self) { try BoxTailnet.verify(helper, pin: paths.tailnetPin) }
    }

    @Test func settingTheBoxUpAgainPinsTheHelperItPutThere() throws {
        let root = URL(fileURLWithPath: "/tmp/kp-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: root) }
        let bin = root.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let paths = HostPaths(environment: ["HOME": root.path, "XDG_STATE_HOME": root.path + "/state", "XDG_RUNTIME_DIR": root.path + "/run", "XDG_CONFIG_HOME": root.path + "/config"])
        let host = bin.appendingPathComponent("kore-host"), helper = bin.appendingPathComponent(BoxTailnet.helperName)
        for (file, text) in [(host, "#!/bin/sh\n"), (helper, "#!/bin/sh\necho old\n")] {
            try Data(text.utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }
        try BoxTailnet.pin(try ReleaseManifest.sha256(helper), to: paths.tailnetPin)
        try Data("#!/bin/sh\necho new\n".utf8).write(to: helper)
        #expect(throws: TailnetError.self, "a helper replaced by setup is refused until it's pinned") { try BoxTailnet.verify(helper, pin: paths.tailnetPin) }
        _ = try HostService.install(.onDemand, executable: host.path, home: root, user: "nobody", paths: paths, run: { _ in HostRan(status: 0) })
        #expect(throws: Never.self) { try BoxTailnet.verify(helper, pin: paths.tailnetPin) }
    }
}
