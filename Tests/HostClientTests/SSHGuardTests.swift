import Foundation
import Testing

@testable import HostClient

/// The live suite's guard (`KORE_NO_SSH=1`, `SSHGuard`): every ssh, scp and rsync-over-ssh to a box
/// goes nowhere at once, as a dead SSH does, and is noted with the flow that asked; `ssh -G`
/// (a local read of the config) is let through. Off, nothing changes.
@Suite("SSH guard", .serialized)
@MainActor
struct SSHGuardTests {
    nonisolated static let alias = "guardbox"
    nonisolated static let refused = ["-o", "ProxyCommand=/usr/bin/false", "-o", "BatchMode=yes"]

    /// On for this test's task only; its uses are those for `alias`-named boxes.
    func guarded<T>(log: String? = nil, _ body: () async throws -> T) async rethrows -> T {
        let path = SSHGuard.log
        SSHGuard.log = log
        defer { SSHGuard.log = path }
        return try await SSHGuard.$forced.withValue(true) { try await body() }
    }

    func mine() -> [SSHGuard.Use] { SSHGuard.uses.filter { $0.alias.hasPrefix(Self.alias) } }

    /// `BoxSSH`'s main-actor head (an async caller would get the other).
    static func head(_ alias: String, options: [String]) -> [String] { BoxSSH.head(alias, options: options) }

    @Test func offNothingChanges() {
        SSHGuard.$forced.withValue(false) {
            let before = mine().count
            #expect(!Self.head(Self.alias, options: ["-T"]).contains("ProxyCommand=/usr/bin/false"))
            #expect(mine().count == before)
        }
    }

    @Test func everyBoxSSHGoesNowhereFirstAndIsNoted() async throws {
        try await guarded {
            // ssh, scp, and rsync's -e: the refusal first, before Kore's options and the route (ssh takes
            // an option's first value).
            #expect(Array(Self.head(Self.alias, options: ["-T"]).dropFirst().prefix(4)) == Self.refused)
            #expect(Array(await BoxSSH.head(Self.alias, program: "/usr/bin/scp", options: ["-q"]).dropFirst().prefix(4)) == Self.refused)
            let box = try #require(SyncBox.ssh(Self.alias))
            let e = try #require(box.rsyncOptions(false).last)
            #expect(e.contains("ProxyCommand=/usr/bin/false"))
            #expect(SSHGuard.SSHTransportArgs.contains("ProxyCommand=/usr/bin/false"))
            // `ssh -G` reads the config only.
            let before = mine().count
            #expect(!Self.head(Self.alias, options: ["-G"]).contains("ProxyCommand=/usr/bin/false"))
            #expect(mine().count == before)
            let uses = mine().filter { $0.alias == Self.alias }
            #expect(uses.count >= 4 && uses.allSatisfy { $0.alias == Self.alias })
            #expect(Set(uses.map(\.program)).isSuperset(of: ["ssh", "scp"]))
            // The flow names who asked (this test), not the guard or BoxSSH.
            #expect(uses.allSatisfy { !($0.flow.first ?? "").contains("HostClient.SSHGuard.") && !($0.flow.first ?? "").contains("HostClient.BoxSSH.") }, "\(uses.map(\.flow))")
            #expect(uses.contains { $0.flow.contains { $0.contains("HostClientTests.SSHGuardTests.everyBoxSSHGoesNowhereFirstAndIsNoted") } }, "\(uses.map(\.flow))")
        }
    }

    @Test(.enabled(if: FileManager.default.isExecutableFile(atPath: "/usr/bin/ssh")))
    func aRealSSHEndsAtOnceAsADeadOneAndTheLogSaysWhichFlow() async throws {
        let log = FileManager.default.temporaryDirectory.appendingPathComponent("kore-no-ssh-\(UUID().uuidString.prefix(6)).jsonl")
        defer { try? FileManager.default.removeItem(at: log) }
        try await guarded(log: log.path) {
            let clock = ContinuousClock()
            let started = clock.now
            let ran = await BoxShell().run(Self.alias + ".invalid", "true")
            // ssh's own 255, well inside its 10 s ConnectTimeout: nothing went on the network.
            #expect(ran.status == 255, "\(ran)")
            #expect(clock.now - started < .seconds(5))
            let lines = try String(contentsOf: log, encoding: .utf8).split(separator: "\n")
            #expect(lines.count == 1)
            let line = try #require(try JSONSerialization.jsonObject(with: Data(lines[0].utf8)) as? [String: Any])
            #expect(line["alias"] as? String == Self.alias + ".invalid" && line["program"] as? String == "ssh")
            let flow = try #require(line["flow"] as? [String])
            #expect(flow.first?.contains("HostClient.BoxShell.run") == true && flow.contains { $0.contains("SSHGuardTests") }, "\(flow)")
        }
    }
}

extension SSHGuard {
    /// The link's own SSH attach as it would start now (`SSHTransport.arguments`), for the test.
    @MainActor static var SSHTransportArgs: [String] { SSHTransport.arguments(alias: SSHGuardTests.alias, grant: "g") }
}
