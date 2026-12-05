// korenet-live: every Mac ↔ box interaction against a real box, over KoreNet only (the owner's
// rule: Kore never depends on SSH). Run by scripts/tests/korenet-live/run.sh, which builds this
// and keeps the run's folder; the suite's own tailnet node is signed in once by sign-in.py.
//
// Over KoreNet only, every phase (the owner, 2026-11-28): SSHGuard is on for the whole run and any
// ssh/scp/rsync-over-ssh Kore starts is a failure naming its flow and phase. The box is reached for
// setup and restore by admin steps (Admin.swift: sh files this harness's own ssh runs there over
// the LAN, never Kore's BoxSSH), files by Kore's own copy (FileCarry, over a kore pipe). Phases: setup (the box's
// binaries saved, a restore timer armed, a scratch folder), enroll (pending on the box, allowed
// there by `kore-host devices allow`), the suite on the box as it was, the box on this Mac's own
// kore-host build (jobs, restart), restore (its kore-host and .prev as they were, this Mac's device
// and everything made gone). One line per case, a table at the end (summary.md), exit 1 on any failure.
#if os(macOS)
import Darwin
import Foundation
import HostClient
import KoreCore
import KoreNet
import LinkProtocol
import src
import Tailnet

func now() -> Double { Date().timeIntervalSince1970 }
func say(_ line: String) {
    print(line)
    fflush(stdout)
}

let env = ProcessInfo.processInfo.environment
/// The box (its name in Kore, as its tailnet node goes by it), and a folder it serves. Required.
let boxName = env["KORE_LIVE_BOX"] ?? ""
let boxFolder = env["KORE_LIVE_BOX_FOLDER"] ?? ""
let home = URL(fileURLWithPath: env["KORE_LIVE_HOME"] ?? FileManager.default.temporaryDirectory.appendingPathComponent("korenet-live").path, isDirectory: true)
let runID = env["KORE_LIVE_RUN"] ?? String(UUID().uuidString.prefix(6)).lowercased()
let runFolder = home.appendingPathComponent("run-\(runID)", isDirectory: true)
let hostBin = env["KORE_LIVE_HOSTBIN"]
/// This Mac's kore-tailnet for the box (Linux, `.xz` or not): put beside its kore-host build.
let tailnetBin = env["KORE_LIVE_TAILNETBIN"].flatMap { $0.isEmpty ? nil : $0 }
/// This Mac's Kore version (the repo's VERSION), as Update pushes it.
let macVersion = env["KORE_LIVE_MAC_VERSION"] ?? "0.0.0"
/// The admin route (the harness's own ssh, never Kore's): the box's address on the LAN and its
/// ssh config entry. Required.
let adminHost = env["KORE_LIVE_ADMIN_HOST"] ?? ""
let adminAlias = env["KORE_LIVE_ADMIN_ALIAS"] ?? ""
let only = env["KORE_LIVE_ONLY"].map { Set($0.split(separator: ",").map(String.init)) }

// MARK: - Results

enum Outcome: String { case pass = "✔", fail = "✘", skip = "–" }

struct CaseResult {
    var id: String
    var area: String
    var what: String
    var outcome: Outcome
    var seconds: Double
    var detail: String
    var owner: String
}

/// A case's verdict: nil passed, `skip(…)` didn't run (never counted as passed), else what failed.
enum Verdict {
    case pass(String = "")
    case fail(String)
    case skip(String)
}

final class Once<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Never>?
    func hold(_ c: CheckedContinuation<T, Never>) { lock.withLock { continuation = c } }
    func resume(_ value: T) {
        let c = lock.withLock { () -> CheckedContinuation<T, Never>? in
            defer { continuation = nil }
            return continuation
        }
        c?.resume(returning: value)
    }
}

@MainActor
final class Suite {
    private(set) var results: [CaseResult] = []

    func run(_ id: String, _ area: String, _ what: String, owner: String, within: Double = 60, _ body: @escaping @MainActor () async -> Verdict) async {
        if let only, !only.contains(id), !only.contains(area) { return }
        let start = now()
        let verdict = await bounded(within, or: Verdict.fail("no answer within \(Int(within))s")) { await body() }
        let took = now() - start
        let (outcome, detail): (Outcome, String) = switch verdict {
        case .pass(let note): (.pass, note)
        case .fail(let why): (.fail, why)
        case .skip(let why): (.skip, why)
        }
        results.append(CaseResult(id: id, area: area, what: what, outcome: outcome, seconds: took, detail: detail, owner: owner))
        say(String(format: "%@ %-5@ %-58@ %6.1fs  %@", outcome.rawValue, id, String(what.prefix(58)), took, detail))
    }

    func bounded<T: Sendable>(_ seconds: Double, or fallback: T, _ work: @escaping @MainActor () async -> T) async -> T {
        let once = Once<T>()
        return await withCheckedContinuation { (continuation: CheckedContinuation<T, Never>) in
            once.hold(continuation)
            Task { @MainActor in once.resume(await work()) }
            Task {
                try? await Task.sleep(for: .milliseconds(Int(seconds * 1000)))
                once.resume(fallback)
            }
        }
    }
}

/// Waits for `condition`, at most `within` seconds: how long it took, or nil.
@MainActor func until(_ within: Double, every: Double = 0.2, _ condition: () async -> Bool) async -> Double? {
    let start = now()
    while true {
        if await condition() { return now() - start }
        if now() - start > within { return nil }
        try? await Task.sleep(for: .milliseconds(Int(every * 1000)))
    }
}

/// Why a step didn't go, as a line.
struct Why: Error { let line: String; init(_ line: String) { self.line = line } }

struct Ran {
    var status: Int32
    var out: String
    var ok: Bool { status == 0 }
}

// MARK: - The run

/// The run's phases, each from when it began: the guard's uses are told by phase.
@MainActor enum Phases { static var list: [(name: String, at: Double)] = [] }
@MainActor func phase(_ name: String) {
    Phases.list.append((name, now()))
    say("— phase \(name)")
}

@MainActor
func main() async -> Int32 {
    guard ![boxName, boxFolder, adminHost, adminAlias].contains(where: \.isEmpty) else {
        say("usage: KORE_LIVE_BOX=<box> KORE_LIVE_BOX_FOLDER=<served folder> KORE_LIVE_ADMIN_HOST=<LAN address> KORE_LIVE_ADMIN_ALIAS=<ssh entry> korenet-live")
        return 2
    }
    try? FileManager.default.createDirectory(at: runFolder, withIntermediateDirectories: true)
    let suite = Suite()
    let scratch = "korenet-live-\(runID)"
    let guardLog = runFolder.appendingPathComponent("no-ssh.jsonl").path
    SSHGuard.log = guardLog
    SSHGuard.turn(true)
    say("korenet-live run \(runID): box \(boxName):\(boxFolder) over KoreNet only (SSH refused), folder \(runFolder.path)")
    let admin = Admin(folder: home.appendingPathComponent("admin", isDirectory: true), run: runID)
    let bin = "~/.local/bin"

    // MARK: Setup (an admin step, over KoreNet)

    phase("setup")
    let before = await admin.run("setup", "save the box's kore-host and .prev, arm a 180 min restore timer, make a scratch folder", [
        "\(bin)/kore-host --version",
        "echo kh=$(sha256sum \(bin)/kore-host | cut -c1-16)",
        "echo prev=$(sha256sum \(bin)/kore-host.prev | cut -c1-16)",
        "[ -e \(bin)/kore-host.live-orig ] || cp -p \(bin)/kore-host \(bin)/kore-host.live-orig",
        "[ -e \(bin)/kore-host.prev.live-orig ] || cp -p \(bin)/kore-host.prev \(bin)/kore-host.prev.live-orig",
        // Its tailnet helper too: this Mac's build of it goes beside this Mac's kore-host.
        "echo tn=$(sha256sum \(bin)/kore-tailnet | cut -c1-16)",
        "[ -e \(bin)/kore-tailnet.live-orig ] || cp -p \(bin)/kore-tailnet \(bin)/kore-tailnet.live-orig",
        "echo unit=$(sha256sum ~/.config/systemd/user/kore-host.service | cut -c1-16)",
        // A push writes kore-host's unit again (as its release writes it): kept, put back by restore.
        "[ -e ~/.config/systemd/user/kore-host.service.live-orig ] || cp -p ~/.config/systemd/user/kore-host.service ~/.config/systemd/user/kore-host.service.live-orig",
        "echo backups=$(ls \(bin)/kore-host.live-orig \(bin)/kore-host.prev.live-orig \(bin)/kore-tailnet.live-orig ~/.config/systemd/user/kore-host.service.live-orig | wc -l)",
        "systemctl --user stop korenet-live-restore.timer korenet-live-restore.service 2>/dev/null; echo old-timer=stopped",
        // The safety net: should this run die part-way, the box's own binaries come back by themselves.
        "systemd-run --user --quiet --unit=korenet-live-restore --on-active=180min /bin/sh -c 'cd $HOME/.local/bin && mv -f kore-host.live-orig kore-host && mv -f kore-host.prev.live-orig kore-host.prev; [ -e kore-tailnet.live-orig ] && mv -f kore-tailnet.live-orig kore-tailnet; U=$HOME/.config/systemd/user/kore-host.service; [ -e $U.live-orig ] && mv -f $U.live-orig $U && systemctl --user daemon-reload; for n in korenet-live korenet-live-phone; do for i in 1 2 3 4; do ./kore-host devices remove $n || break; done; done; systemctl --user restart kore-host'",
        "echo timer=$(systemctl --user is-active korenet-live-restore.timer)",
        "mkdir -p ~/\(scratch)/repo ~/\(scratch)/drop",
        "git -C ~/\(scratch)/repo init -q",
        "echo one > ~/\(scratch)/repo/tracked.txt",
        "git -C ~/\(scratch)/repo add tracked.txt",
        "git -C ~/\(scratch)/repo -c user.name=korenet-live -c user.email=korenet-live commit -qm one",
        "echo two > ~/\(scratch)/repo/untracked.txt",
        "echo repo=$(git -C ~/\(scratch)/repo status --porcelain | tr ' ' _)",
        "echo home=$HOME",
        "echo gitname=$(git config --global user.name | tr ' ' _)",
        "echo gitemail=$(git config --global user.email)",
        "echo devices=$(\(bin)/kore-host devices | grep -c korenet-live)",
    ])
    let kh = echoed("kh", before.out), prev = echoed("prev", before.out)
    guard before.ok, let boxHome = echoed("home", before.out), let kh, let prev, echoed("timer", before.out) == "active", echoed("backups", before.out) == "4" else {
        say("setup failed (\(before.out.suffix(400))): nothing run; restore next")
        await restore(suite, nil, admin, key: "", scratch: scratch, shas: [kh ?? "?", prev ?? "?", echoed("unit", before.out) ?? "?", echoed("tn", before.out) ?? "?"])
        return finish(suite, guardLog: guardLog, admin: admin)
    }
    let gitName = (echoed("gitname", before.out) ?? "").replacingOccurrences(of: "_", with: " ")
    let gitEmail = echoed("gitemail", before.out) ?? ""
    let scratchPath = boxHome + "/" + scratch
    let shas = [kh, prev, echoed("unit", before.out) ?? "?", echoed("tn", before.out) ?? "?"]

    let helper = URL(fileURLWithPath: env["KORE_LIVE_HELPER"] ?? "/Applications/Kore.app/Contents/Helpers/kore-tailnet")
    let live = Live(folder: runFolder, node: home, helper: helper, nodeName: "korenet-live")
    live.macVersion = macVersion
    live.hostBuild = env["KORE_LIVE_HOSTRAW"].map { URL(fileURLWithPath: $0) }

    await suite.run("K1", "setup", "test Kore on the suite's own tailnet node (korenet-live)", owner: "Arsenal", within: 90) {
        live.launch()
        // Read as the Devices popup opening reads it (Kore never reads it on a timer); the bus alone
        // is what's measured first.
        let bus = await until(20, { live.net.state == .sidecar && live.net.status?.backendState == .running })
        guard let took = await until(60, {
            live.net.readStatus()
            return live.net.state == .sidecar && live.net.status?.backendState == .running
        }) else {
            return .fail("tailnet \(live.net.state) \(String(describing: live.net.status?.backendState))")
        }
        return bus != nil ? .pass(String(format: "running in %.1fs", bus!)) : .fail(String(format: "running only once read (%.1fs after 20 s): the bus didn't say so", took))
    }

    phase("enroll")
    var key = ""
    await suite.run("E1", "setup", "enrolled over KoreNet: pending on the box, allowed there, the link on KoreNet", owner: "Remote", within: 400) {
        switch await enroll(live, admin) {
        case .failure(let why): return .fail(why.line)
        case .success(let found): key = found
        }
        live.open(key)
        guard let took = await until(90, { live.onNet(key) }) else { return .fail(live.describe(key)) }
        return .pass(String(format: "linked in %.1fs", took))
    }
    await suite.run("U0", "upgrade", "the old SSH → KoreNet upgrade path", owner: "Remote") { .skip("SSH is refused for the whole run (owner, 2026-11-28)") }
    guard !key.isEmpty, live.onNet(key) else {
        say("not on KoreNet: the suite can't run; restoring")
        await restore(suite, live, admin, key: key, scratch: scratch, shas: shas)
        return finish(suite, guardLog: guardLog, admin: admin)
    }
    let alias = key

    // MARK: The suite on the box as it was (KoreNet only)

    phase("suite")
    await coreCases(suite, live, alias: alias, scratchPath: scratchPath)
    await olderBoxCases(suite, live, alias: alias)

    // MARK: The box on this Mac's own kore-host build

    phase("swap")
    // A restart ends the turns working there (the owner's too): only while none is.
    _ = await until(180, { busyChats(live, alias) == 0 })
    if busyChats(live, alias) > 0 {
        await suite.run("R1", "upgrade", "this Mac's kore-host build on the box", owner: "Arsenal") { .skip("\(busyChats(live, alias)) chats working on the box: no restart") }
    } else if let hostBin {
        var put = Ran(status: 1, out: "")
        await suite.run("R0", "upgrade", "this Mac's kore-host build carried to the box by Kore's copy over KoreNet (FileCarry)", owner: "Remote", within: 600) {
            let start = now()
            // Copies go over a kore pipe only with kore-command beside this runner (run.sh builds it).
            guard BoxPipe.helper != nil else { return .fail("no pipe helper: kore-command isn't beside korenet-live") }
            put = await copyToBox(live, alias, URL(fileURLWithPath: hostBin), into: scratchPath + "/drop")
            guard put.ok else { return .fail(put.out) }
            if let tailnetBin {
                put = await copyToBox(live, alias, URL(fileURLWithPath: tailnetBin), into: scratchPath + "/drop")
                guard put.ok else { return .fail("its kore-tailnet: " + put.out) }
            }
            return .pass(String(format: "%.1f MB in %.1fs", Double((try? FileManager.default.attributesOfItem(atPath: hostBin)[.size] as? Int) ?? 0) / 1e6, now() - start))
        }
        if put.ok {
            put = await swapHost(admin, scratchPath: scratchPath, name: URL(fileURLWithPath: hostBin).lastPathComponent, tailnet: tailnetBin.map { URL(fileURLWithPath: $0).lastPathComponent })
        }
        phase("swapped")
        await suite.run("R1", "upgrade", "kore-host restarted on this Mac's build: relinks on KoreNet in seconds, no SSH", owner: "Remote", within: 200) {
            guard put.ok else { return .fail("couldn't put the build there: \(put.out.suffix(200))") }
            let start = now()
            // The swap restarts it 30 s after the step ends.
            _ = await until(90, { !(live.link(alias)?.isOnline ?? false) })
            let went = now()
            guard let took = await until(100, { live.onNet(alias) && (live.link(alias)?.caps.contains(JobWire.cap) == true) }) else {
                return .fail("caps \(live.link(alias)?.caps.sorted() ?? []) · \(live.describe(alias))")
            }
            let detail = String(format: "relinked with jobs %.1fs after it went (%.1fs from the step) · %@", took, now() - start, live.link(alias)?.hostVersion ?? "?")
            return took < 30 ? .pass(detail) : .fail("over 30 s: " + detail + String(format: " (went %.0fs in)", went - start))
        }
        await jobCases(suite, live, alias: alias, gitName: gitName, gitEmail: gitEmail)
        await phoneCases(suite, live, admin, alias: alias, scratch: runFolder, macVersion: macVersion)
        phase("update")
        if let raw = live.hostBuild {
            await updateCases(suite, live, admin, alias: alias, hostBin: raw, scratch: runFolder, macVersion: macVersion)
        } else {
            await suite.run("U1", "upgrade", "push rows", owner: "Arsenal") { .skip("KORE_LIVE_HOSTRAW not given") }
        }
        phase("suite·b")
        await coreCases(suite, live, alias: alias, scratchPath: scratchPath, tag: "b")
        await scanCases(suite, live, alias: alias)
    } else {
        await suite.run("R1", "upgrade", "this Mac's kore-host build on the box", owner: "Arsenal") { .skip("KORE_LIVE_HOSTBIN not given") }
    }

    // MARK: Restore

    await restore(suite, live, admin, key: alias, scratch: scratch, shas: shas)
    return finish(suite, guardLog: guardLog, admin: admin)
}

/// This Mac enrolled on the box over the tailnet: a stranger's dial leaves it pending there, an
/// admin step allows it (`kore-host devices allow`), the next dial is trusted and pins the box. Its key.
@MainActor
func enroll(_ live: Live, _ admin: Admin) async -> Result<String, Why> {
    guard let made = live.net.claimMac() else { return .failure(Why("KoreNet doesn't reach a tailnet")) }
    // The tailnet's map comes a moment after it's running.
    let names: Set<String> = [boxName + "-kore", boxName]
    func box() -> TailnetStatus.Peer? {
        let peers: [TailnetStatus.Peer] = live.net.status?.peers ?? []
        return peers.first { (peer: TailnetStatus.Peer) -> Bool in peer.online && names.contains(peer.hostName) && peer.os == "linux" }
    }
    _ = await until(60, every: 1) {
        live.net.readStatus()
        return box() != nil
    }
    let peers = live.net.status?.peers ?? []
    guard let node = box() else {
        return .failure(Why("no online \(boxName) node among \(peers.map(\.hostName))"))
    }
    let name = boxName, nodeKey = node.publicKey
    func learn() async -> Result<BoxClaim, ClaimFailure> {
        await Task.detached { () -> Result<BoxClaim, ClaimFailure> in
            do { return NetClaim.learn(try made(), nodeKey: nodeKey, name: name) } catch { return .failure(.unreachable("\(error)")) }
        }.value
    }
    var claim: BoxClaim
    switch await learn() {
    case .success(let known): claim = known
    case .failure(.notWaiting):
        let bin = "~/.local/bin"
        let allowed = await admin.run("enroll", "allow this run's test Mac (korenet-live, pending since its dial) on the box", [
            "\(bin)/kore-host devices",
            "\(bin)/kore-host devices allow --owner \"$(\(bin)/kore-host devices | awk -F'\\t' '$1==\"pending\" && $3==\"korenet-live\" {print $2; exit}')\"",
            "echo devices=$(\(bin)/kore-host devices | grep -v '^pending' | grep -c korenet-live)",
        ])
        guard allowed.ok else { return .failure(Why(allowed.out)) }
        // Its next dial is trusted (a few tries: the allow may be a moment behind).
        var last = ClaimFailure.notWaiting
        var got: BoxClaim?
        for _ in 0..<6 {
            switch await learn() {
            case .success(let known): got = known
            case .failure(let why): last = why
            }
            if got != nil { break }
            try? await Task.sleep(for: .seconds(5))
        }
        guard let got else { return .failure(Why("after allow: \(last) · " + allowed.out.suffix(200))) }
        claim = got
    case .failure(let why): return .failure(Why("\(why)"))
    }
    let pinning = claim
    let finished = await Task.detached { () -> Result<Void, ClaimFailure> in
        // Allowed on the box already: its welcome comes before any claim, so no code is asked.
        do { return NetClaim.finish(try made(), pinning, code: "") } catch { return .failure(.unreachable("\(error)")) }
    }.value
    if case .failure(let why) = finished { return .failure(Why("pin: \(why)")) }
    live.net.claimed(claim)
    return .success(claim.id.raw)
}

/// This Mac's build, carried into the scratch folder, swapped in by an admin step: checked, put in
/// place of the box's, the service restarted 30 s after the step ends (its step answers first).
/// kore-host.prev isn't touched (restore puts the original kore-host back).
@MainActor
func swapHost(_ admin: Admin, scratchPath: String, name: String, tailnet: String? = nil) async -> Ran {
    let drop = scratchPath + "/drop"
    let unpack = { (file: String, to: String) in file.hasSuffix(".xz") ? "xz -dc \(drop)/\(file) > \(drop)/\(to)" : "cp -f \(drop)/\(file) \(drop)/\(to)" }
    var lines = [
        unpack(name, "kore-host.new"),
        "chmod 755 \(drop)/kore-host.new",
        "\(drop)/kore-host.new --version",
        "echo new=$(sha256sum \(drop)/kore-host.new | cut -c1-16)",
        "echo prev=$(sha256sum ~/.local/bin/kore-host.prev | cut -c1-16)",
    ]
    var put = "cp -f \(drop)/kore-host.new $HOME/.local/bin/kore-host.swap && mv -f $HOME/.local/bin/kore-host.swap $HOME/.local/bin/kore-host"
    if let tailnet {
        lines += [
            unpack(tailnet, "kore-tailnet.new"),
            "chmod 755 \(drop)/kore-tailnet.new",
            // This Mac's build: Kore's port only, so it takes -port.
            "echo tnport=$(\(drop)/kore-tailnet.new -h 2>&1 | grep -c -- -port)",
            "echo tnnew=$(sha256sum \(drop)/kore-tailnet.new | cut -c1-16)",
        ]
        put += " && cp -f \(drop)/kore-tailnet.new $HOME/.local/bin/kore-tailnet.swap && mv -f $HOME/.local/bin/kore-tailnet.swap $HOME/.local/bin/kore-tailnet"
    }
    lines += [
        "systemd-run --user --quiet --unit=korenet-live-swap --on-active=30s /bin/sh -c '\(put) && systemctl --user restart kore-host'",
        "echo swap=scheduled",
    ]
    let ran = await admin.run("swap", "put this Mac's kore-host build\(tailnet == nil ? "" : " and its kore-tailnet") (carried over KoreNet) in place of the box's; restart in 30 s", lines)
    guard ran.ok, echoed("swap", ran.out) == "scheduled", ran.out.contains("kore-host ") else { return Ran(status: 1, out: ran.out) }
    if tailnet != nil, echoed("tnport", ran.out) != "1" { return Ran(status: 1, out: "its kore-tailnet takes no -port (not this Mac's build): " + ran.out.suffix(200)) }
    return ran
}

/// The box as it was: its folders' config without the scratch folder, kore-host and .prev back,
/// restarted (an admin step); this Mac's link back on 0.3.10; then this Mac's device removed and a
/// last read-only look (a second step).
@MainActor
func restore(_ suite: Suite, _ live: Live?, _ admin: Admin, key: String, scratch: String, shas: [String]) async {
    phase("restore")
    let bin = "~/.local/bin"
    var going: Double?
    await suite.run("Z1", "restore", "box restored over KoreNet: its config, kore-host and .prev back, restarted, relinked", owner: "Arsenal", within: 700) {
        if let live, !key.isEmpty {
            _ = await until(170, { busyChats(live, key) == 0 })
            if busyChats(live, key) > 0 { return .fail("chats working on the box: restore needs a restart, not done") }
        }
        let undone = await admin.run("restore", "put the box back: scratch folder out of the config and gone, kore-host and .prev back, restart in 30 s", [
            "systemctl --user stop korenet-live-restore.timer korenet-live-restore.service 2>/dev/null; echo timer=stopped",
            "python3 -c 'import json,os; p=os.path.expanduser(\"~/.config/kore-host/config.json\"); c=json.load(open(p)); c[\"folders\"]=[f for f in c.get(\"folders\",[]) if \"/\(scratch)\" not in f]; c.update(closed=[f for f in c[\"closed\"] if \"/\(scratch)\" not in f]) if \"closed\" in c else None; json.dump(c,open(p,\"w\"),indent=2,sort_keys=True)'; echo config=edited",
            "echo folders=$(grep -c '\(scratch)' ~/.config/kore-host/config.json)",
            "rm -rf ~/\(scratch); echo scratch=$(ls -d ~/\(scratch) 2>/dev/null | wc -l)",
            "systemd-run --user --quiet --unit=korenet-live-undo --on-active=30s /bin/sh -c 'cd $HOME/.local/bin && mv -f kore-host.live-orig kore-host && mv -f kore-host.prev.live-orig kore-host.prev && { [ ! -e kore-tailnet.live-orig ] || mv -f kore-tailnet.live-orig kore-tailnet; } && U=$HOME/.config/systemd/user/kore-host.service && mv -f $U.live-orig $U && systemctl --user daemon-reload && systemctl --user restart kore-host'",
            "echo restore=scheduled",
        ])
        going = now()
        guard undone.ok, echoed("restore", undone.out) == "scheduled" else { return .fail("not scheduled: \(undone.out.suffix(300))") }
        guard let live, !key.isEmpty else { return .pass("scheduled (no link to watch)") }
        _ = await until(90, { !(live.link(key)?.isOnline ?? false) })
        guard let took = await until(100, { live.onNet(key) }) else { return .fail("not relinked after restore · \(live.describe(key))") }
        return .pass(String(format: "relinked in %.1fs on %@", took, live.link(key)?.hostVersion ?? "?"))
    }
    if let live, !key.isEmpty { live.close(key) }
    // This Mac's device goes last (its link with it), then a read-only look.
    if let going, now() - going < 35 { try? await Task.sleep(for: .seconds(35 - (now() - going))) }
    await suite.run("Z2", "restore", "the box as it was: kore-host, .prev and unit hashes, no test device, scratch, backups or timer", owner: "Arsenal", within: 400) {
        let look = await admin.run("finish", "remove this run's test Mac and phone (korenet-live, \(BoxPhone.name)), then look: all as it was", [
            "for n in korenet-live \(BoxPhone.name); do for i in 1 2 3 4; do \(bin)/kore-host devices remove $n || break; done; done",
            "\(bin)/kore-host --version",
            "echo kh=$(sha256sum \(bin)/kore-host | cut -c1-16)",
            "echo prev=$(sha256sum \(bin)/kore-host.prev | cut -c1-16)",
            "echo devices=$(\(bin)/kore-host devices | grep -c korenet-live)",
            "echo scratch=$(ls -d ~/\(scratch) 2>/dev/null | wc -l)",
            "echo unit=$(sha256sum ~/.config/systemd/user/kore-host.service | cut -c1-16)",
            "echo tn=$(sha256sum \(bin)/kore-tailnet | cut -c1-16)",
            "echo backups=$(ls \(bin)/kore-host.live-orig \(bin)/kore-host.prev.live-orig \(bin)/kore-tailnet.live-orig ~/.config/systemd/user/kore-host.service.live-orig 2>/dev/null | wc -l)",
            "echo folders=$(grep -c '\(scratch)' ~/.config/kore-host/config.json)",
            "echo active=$(systemctl --user is-active kore-host)",
            "echo timer=$(systemctl --user is-active korenet-live-restore.timer)",
        ])
        guard look.ok else { return .fail(look.out) }
        var wrong: [String] = []
        let hashes = [echoed("kh", look.out) ?? "?", echoed("prev", look.out) ?? "?", echoed("unit", look.out) ?? "?", echoed("tn", look.out) ?? "?"]
        if hashes != shas { wrong.append("kore-host/.prev/unit/kore-tailnet \(hashes) ≠ \(shas)") }
        for (k, want) in [("devices", "0"), ("scratch", "0"), ("backups", "0"), ("folders", "0"), ("active", "active")] where echoed(k, look.out) != want {
            wrong.append("\(k)=\(echoed(k, look.out) ?? "?")")
        }
        if echoed("timer", look.out) == "active" { wrong.append("restore timer still armed") }
        let version = look.out.split(separator: "\n").first { $0.contains("kore-host 0.") }.map(String.init) ?? "?"
        return wrong.isEmpty ? .pass(version) : .fail(wrong.joined(separator: "; "))
    }
}

@MainActor
func finish(_ suite: Suite, guardLog: String, admin: Admin) -> Int32 {
    // The guard: every SSH Kore tried is a failure naming its flow; 0 in each phase is that phase's pass.
    let uses = (try? String(contentsOfFile: guardLog, encoding: .utf8))?.split(separator: "\n") ?? []
    var byPhase: [String: [String: Int]] = [:]
    for line in uses {
        guard let object = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
        let at = object["at"] as? Double ?? 0
        let name = Phases.list.last(where: { $0.at <= at })?.name ?? "start"
        let flow = (object["flow"] as? [String])?.first(where: { !$0.contains("HostClient.BoxShell.") && !$0.contains("SyncBox.") }) ?? (object["flow"] as? [String])?.first ?? "?"
        byPhase[name, default: [:]]["\(object["program"] as? String ?? "?") ← \(flow)", default: 0] += 1
    }
    var results = suite.results
    for (i, p) in Phases.list.enumerated() {
        let flows = byPhase[p.name] ?? [:]
        let id = "NS\(i)"
        if flows.isEmpty {
            results.append(CaseResult(id: id, area: "guard", what: "no ssh/scp/rsync-over-ssh by Kore in phase \(p.name)", outcome: .pass, seconds: 0, detail: "", owner: "Arsenal"))
        } else {
            for (flow, count) in flows.sorted(by: { $0.value > $1.value }) {
                results.append(CaseResult(id: id, area: "guard", what: "SSH attempted ×\(count) in phase \(p.name)", outcome: .fail, seconds: 0, detail: flow, owner: "Remote"))
            }
        }
    }
    let failed = results.filter { $0.outcome == .fail }
    let skipped = results.filter { $0.outcome == .skip }
    var table = "| | id | area | case | time | detail | owner |\n|---|---|---|---|---|---|---|\n"
    for r in results.sorted(by: { ($0.outcome == .fail ? 0 : $0.outcome == .skip ? 2 : 1, $0.id) < ($1.outcome == .fail ? 0 : $1.outcome == .skip ? 2 : 1, $1.id) }) {
        table += "| \(r.outcome.rawValue) | \(r.id) | \(r.area) | \(r.what) | \(String(format: "%.1fs", r.seconds)) | \(r.detail.replacingOccurrences(of: "|", with: "/").prefix(220)) | \(r.outcome == .pass ? "" : r.owner) |\n"
    }
    let head = "korenet-live \(runID): \(results.count - failed.count - skipped.count) passed, \(failed.count) failed, \(skipped.count) not run · admin steps \(admin.asked.joined(separator: ", "))\n\n"
    try? (head + table).write(to: runFolder.appendingPathComponent("summary.md"), atomically: true, encoding: .utf8)
    say("\n" + head + table)
    say("KORENET-LIVE DONE")
    return failed.isEmpty ? 0 : 1
}

let code = await main()
exit(code)
#endif
