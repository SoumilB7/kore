// korenet-live's update rows on a box that takes pushes (this Mac's build on it, `updatePush`):
// a push whose bytes don't arrive whole, a build that doesn't run as itself, an older build not
// picked (the box's refusal, and the Mac's own gate), this Mac's build pushed by Update, a hand
// rollback from kore-host.prev; then the box's own restarts (kore-host killed, its tailnet child
// killed) and this Mac's sleep and wake, each with its relink time. Every refusal leaves the box's
// kore-host and kore-host.prev as they were (their hashes read by an admin step).
#if os(macOS)
import AppKit
import Foundation
import HostClient
import KoreCore
import LinkProtocol

/// The box's kore-host: its version line and the hashes of kore-host and kore-host.prev.
@MainActor func boxBinaries(_ admin: Admin, _ name: String) async -> (version: String, kh: String, prev: String)? {
    let bin = "~/.local/bin"
    let ran = await admin.run(name, "look: the box's kore-host and kore-host.prev (read only)", [
        "\(bin)/kore-host --version",
        "echo kh=$(sha256sum \(bin)/kore-host | cut -c1-16)",
        "echo prev=$(sha256sum \(bin)/kore-host.prev 2>/dev/null | cut -c1-16)",
    ])
    guard ran.ok, let kh = echoed("kh", ran.out) else { return nil }
    let version = ran.out.split(separator: "\n").first { $0.hasPrefix("kore-host ") }.map(String.init) ?? "?"
    return (version, kh, echoed("prev", ran.out) ?? "")
}

/// The link back for the rows after a fault that left it down: a status read (as Devices opening
/// does), then kore-host restarted on the box (an admin step) if that isn't enough.
@MainActor func recover(_ live: Live, _ admin: Admin, _ alias: String) async {
    if await until(20, {
        live.net.readStatus()
        return live.onNet(alias)
    }) != nil { return }
    _ = await admin.run("recover", "restart kore-host so the link comes back for the rows after a fault", ["systemctl --user restart kore-host; echo restarted=yes"])
    _ = await until(120, {
        live.net.readStatus()
        return live.onNet(alias)
    })
    say("recovered: " + live.describe(alias))
}

/// This Mac's push of `file` as `version` to the box (`host.update.push`): the box's answer.
/// `tamper`: done to the file a moment after the box asked for it (its SHA-256 already taken).
@MainActor func pushed(
    _ live: Live, _ alias: String, _ file: URL, version: String, downgrade: Bool = false, tamper: (@Sendable (URL) -> Void)? = nil, within: Double = 90
) async -> UpdateWire.Result? {
    guard let link = live.link(alias), let box = BoxUpdates.Box(link) else { return nil }
    let updates = BoxUpdates.shared
    guard updates.push(box, version: version, commit: nil, downgrade: downgrade, binary: { _ in
        if let tamper { Task.detached { try? await Task.sleep(for: .milliseconds(300)); tamper(file) } }
        return (file, false)
    }) else { return nil }
    // Its last word: past `started` (the box took the ask), how it ended.
    _ = await until(within, every: 0.5) { updates.said[box.alias].map { $0.outcome != .started } ?? false }
    return updates.said[box.alias]
}

@MainActor
func updateCases(_ suite: Suite, _ live: Live, _ admin: Admin, alias: String, hostBin: URL, scratch: URL, macVersion: String) async {
    func link() -> HostConnection? { live.link(alias) }
    guard link()?.caps.contains(UpdateWire.pushCap) == true else {
        for id in ["U1", "U2", "U3", "U4", "U5", "U6"] {
            await suite.run(id, "upgrade", "push rows", owner: "Remote") { .skip("the box takes no push (\(UpdateWire.pushCap))") }
        }
        return
    }
    // What the box has now, to see that a refusal changed nothing.
    let start = await boxBinaries(admin, "look-1")

    /// A refusal: its line holds `want`, and kore-host and .prev are as they were.
    func refused(_ result: UpdateWire.Result?, _ want: String, look: String) async -> Verdict {
        guard let result else { return .fail("no answer from the box") }
        guard [.failed, .older].contains(result.outcome), result.line.contains(want) else { return .fail("\(result.outcome.rawValue): \(result.line)") }
        guard let start, let now = await boxBinaries(admin, look) else { return .fail("no look at the box") }
        guard now.kh == start.kh, now.prev == start.prev else { return .fail("the box changed: \(start) → \(now)") }
        return .pass("“\(result.line)” · nothing changed")
    }

    // A copy of this Mac's build to push (a tampered one is never the build itself), unpacked:
    // a pushed piece's name has no .xz, and the box runs what it gets.
    let copy = scratch.appendingPathComponent("push-copy")
    try? FileManager.default.removeItem(at: copy)
    try? FileManager.default.copyItem(at: hostBin, to: copy)

    await suite.run("U1", "upgrade", "checksum mismatch: a push whose bytes change on the way is refused, nothing changed", owner: "Remote", within: 150) {
        let result = await pushed(live, alias, copy, version: macVersion) { file in
            // Its tail rewritten after the SHA-256 went: the box gets other bytes than it was told.
            guard let handle = try? FileHandle(forWritingTo: file), let end = try? handle.seekToEnd(), end > 4096 else { return }
            try? handle.seek(toOffset: end - 4096)
            handle.write(Data(repeating: 0x5A, count: 4096))
            try? handle.close()
        }
        return await refused(result, "checksum differs", look: "look-u1")
    }
    await suite.run("U2", "upgrade", "a build that doesn't run as itself (its --version) is refused, nothing changed", owner: "Remote", within: 150) {
        let stub = scratch.appendingPathComponent("not-kore-host")
        try? "#!/bin/sh\necho not kore-host\n".write(to: stub, atomically: true, encoding: .utf8)
        return await refused(await pushed(live, alias, stub, version: macVersion), "doesn't run here as \(macVersion)", look: "look-u2")
    }
    await suite.run("U3", "upgrade", "an older build not picked: the box refuses it, nothing changed", owner: "Remote", within: 150) {
        let stub = scratch.appendingPathComponent("older-kore-host")
        try? "#!/bin/sh\necho kore-host 0.0.1 (link 1.0)\n".write(to: stub, atomically: true, encoding: .utf8)
        return await refused(await pushed(live, alias, stub, version: "0.0.1"), "newer than 0.0.1", look: "look-u3")
    }
    await suite.run("U4", "upgrade", "an older build not picked: Update on this Mac doesn't send it, and says why", owner: "Remote", within: 60) {
        let saved = BoxList.shared.appVersion
        BoxList.shared.appVersion = { "0.0.1" }
        defer { BoxList.shared.appVersion = saved }
        await BoxList.shared.act(.updateAnyway, on: alias)
        let line = BoxList.shared.box(alias).map { "\($0.status)" } ?? "-"
        // Said on its card, nothing sent: no push answer came.
        return line.contains("newer than this Mac") && line.contains("0.0.1") ? .pass(line) : .fail(line)
    }

    // This Mac's build, as Update sends it: the box swaps itself in, keeps its old one, restarts.
    _ = await until(120, { busyChats(live, alias) == 0 })
    await suite.run("U5", "upgrade", "Update pushes this Mac's build: the box swaps, keeps .prev, restarts, relinks", owner: "Remote", within: 240) {
        guard busyChats(live, alias) == 0 else { return .skip("\(busyChats(live, alias)) chats working on the box: no restart") }
        let begun = now()
        Task { await BoxList.shared.act(.updateAnyway, on: alias) }
        _ = await until(60, { !(link()?.isOnline ?? false) })
        let went = now()
        guard let back = await until(200, { live.onNet(alias) }) else {
            await recover(live, admin, alias)
            return .fail("not back in 200 s: " + live.describe(alias))
        }
        let answer = BoxUpdates.shared.said[link()?.alias ?? alias].map { "\($0.outcome.rawValue) “\($0.line)”" } ?? "-"
        guard let after = await boxBinaries(admin, "look-u5"), let start else { return .fail("no look at the box") }
        // The old one kept as .prev: the binary that ran before.
        guard after.prev == start.kh else { return .fail("kore-host.prev \(after.prev) isn't the one that ran (\(start.kh)) · \(answer)") }
        let said = String(format: "relinked %.1fs after it went (%.1fs in all) · %@ · %@", back, now() - begun, after.version, answer) + (went - begun > 59 ? " · it never went down" : "")
        return back < 30 ? .pass(said) : .fail("slow: " + said)
    }
    await suite.run("U6", "upgrade", "a hand rollback from kore-host.prev: the box runs it, relinks", owner: "Remote", within: 200) {
        guard busyChats(live, alias) == 0 else { return .skip("chats working on the box: no restart") }
        guard let before = await boxBinaries(admin, "look-u6a"), !before.prev.isEmpty else { return .fail("no kore-host.prev on the box") }
        // Only a .prev that Update kept (this Mac's build, U5): never the box's own older one.
        guard let start, before.prev == start.kh else { return .skip("U5 kept no .prev of its own (it's still \(before.prev)): no rollback to the box's older one") }
        let bin = "~/.local/bin"
        let begun = now()
        let ran = await admin.run("rollback", "put kore-host.prev back in place of kore-host, as a hand rollback, and restart it", [
            "mv -f \(bin)/kore-host.prev \(bin)/kore-host",
            "systemctl --user restart kore-host; echo rolled=back",
        ])
        guard ran.ok, echoed("rolled", ran.out) == "back" else { return .fail(ran.out) }
        guard let back = await until(90, { live.onNet(alias) && (link()?.hostVersion != nil) }) else { return .fail("not back: " + live.describe(alias)) }
        guard let after = await boxBinaries(admin, "look-u6b"), after.kh == before.prev else { return .fail("kore-host isn't the .prev it was") }
        return .pass(String(format: "relinked %.1fs after the restart (%.1fs in all) · %@", back, now() - begun, after.version))
    }

    await suite.run("VL", "upgrade", "the version line: a box on another link or Kore version than this Mac's says it needs an update", owner: "Arsenal") {
        let line = live.row(alias).map { "\($0.status) · \($0.line)" } ?? "no row"
        let version = link()?.hostVersion ?? "?"
        guard version != macVersion else {
            return .skip("the box runs \(version), as this Mac: no mismatch to show (its row: \(line)); needs a box on another version")
        }
        return line.contains("needs an update") ? .pass(line) : .fail("\(version) vs \(macVersion): " + line)
    }

    // MARK: This Mac's sleep and wake (posted in this process; the Mac doesn't sleep)

    await suite.run("V1", "faults", "this Mac wakes: every link is probed, the box's stays on KoreNet", owner: "Remote", within: 40) {
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        guard let took = await until(30, { live.onNet(alias) }) else { return .fail(live.describe(alias)) }
        return .pass(String(format: "on KoreNet %.1fs after the wake", took))
    }
    await suite.run("V2", "faults", "asleep 15 s (its tailnet gone), then awake: the link comes back on KoreNet by itself", owner: "Remote", within: 120) {
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.willSleepNotification, object: nil)
        live.net.set(false)
        _ = await until(15, { !(link()?.isOnline ?? false) })
        try? await Task.sleep(for: .seconds(15))
        live.net.set(true)
        NSWorkspace.shared.notificationCenter.post(name: NSWorkspace.didWakeNotification, object: nil)
        if let took = await until(60, { live.onNet(alias) }) { return .pass(String(format: "back %.1fs after the wake", took)) }
        let stuck = live.describe(alias)
        let read = await until(40, {
            live.net.readStatus()
            return live.onNet(alias)
        })
        return .fail("not back by itself in 60 s (\(stuck))" + (read.map { String(format: "; back %.1fs after a status read", $0) } ?? "; not after a status read either"))
    }
    // MARK: The box's own restarts

    for (id, what, line) in [
        ("R2", "kore-host killed (SIGKILL): systemd starts it again, the link comes back on KoreNet", "kill -9 $(systemctl --user show -p MainPID --value kore-host); echo killed=yes"),
        ("R3", "the box's tailnet (kore-host's kore-tailnet child) killed: it comes back, so does the link", "pkill -9 -u $(id -u) -f '/.local/bin/kore-tailnet -socket' && echo killed=yes"),
    ] {
        await suite.run(id, "faults", what, owner: "Remote", within: 200) {
            guard busyChats(live, alias) == 0 else { return .skip("chats working on the box: no restart") }
            guard live.onNet(alias) else { return .fail("not linked before: " + live.describe(alias)) }
            let begun = now()
            let ran = await admin.run(id.lowercased() + "-kill", what, [line])
            guard ran.ok, echoed("killed", ran.out) == "yes" else { return .fail(ran.out) }
            _ = await until(30, { !(link()?.isOnline ?? false) })
            let went = now() - begun
            guard let back = await until(150, { live.onNet(alias) }) else {
                let stuck = live.describe(alias)
                await recover(live, admin, alias)
                return .fail("not back in 150 s · " + stuck)
            }
            let said = String(format: "went after %.1fs, back %.1fs later", went, back)
            return back < 30 ? .pass(said) : .fail("slow: " + said)
        }
    }

}
#endif
