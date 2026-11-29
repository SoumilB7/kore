// korenet-live's cases: each one interaction (or one fault) over KoreNet, its verdict and time.
// Owners: who answers a failure (Remote: KoreNet, the link and boxes; Arsenal: this runner and
// the agent channel; Kore-main: anything else, to route).
#if os(macOS)
import CryptoKit
import Foundation
import HostClient
import KoreCore
import LinkProtocol
import src

/// The box's chats working now (the owner's too): a restart would end their turns.
@MainActor func busyChats(_ live: Live, _ alias: String) -> Int {
    live.link(alias)?.chats.values.filter(\.running).count ?? 0
}

@MainActor
func coreCases(_ suite: Suite, _ live: Live, alias: String, scratchPath: String, tag: String = "") async {
    let t = tag.isEmpty ? "" : "·" + tag
    func link() -> HostConnection? { live.link(alias) }

    // MARK: Link

    await suite.run("L1" + t, "link", "link up on KoreNet (route net), caps said", owner: "Remote") {
        guard let link = link(), live.onNet(alias) else { return .fail(live.describe(alias)) }
        return .pass("kore-host \(link.hostVersion ?? "?") caps \(link.caps.count): pipe=\(link.caps.contains(LinkPipe.cap)) jobs=\(link.caps.contains(JobWire.cap)) push=\(link.caps.contains(UpdateWire.pushCap)) fsOps2=\(link.caps.contains(LinkFsOps.cap))")
    }
    await suite.run("L2" + t, "link", "Check again over KoreNet: Ready, no SSH", owner: "Remote", within: 45) {
        await BoxList.shared.act(.checkAgain, on: alias)
        let status = BoxList.shared.box(alias)?.status
        return status == .ready ? .pass() : .fail("card \(status.map { "\($0)" } ?? "-")")
    }
    await suite.run("L3" + t, "link", "link dropped (relink): back on KoreNet", owner: "Remote", within: 60) {
        link()?.relink("korenet-live")
        try? await Task.sleep(for: .milliseconds(300))
        guard let took = await until(55, { live.onNet(alias) }) else { return .fail(live.describe(alias)) }
        return took < 15 ? .pass(String(format: "%.1fs", took)) : .fail(String(format: "back, but in %.1fs", took))
    }
    await suite.run("L4" + t, "link", "this Mac's tailnet down then up: the link comes back on KoreNet", owner: "Remote", within: 140) {
        live.net.set(false)
        _ = await until(20, { !(link()?.isOnline ?? false) })
        let wentDown = !(link()?.isOnline ?? false)
        live.net.set(true)
        if let took = await until(60, { live.onNet(alias) }) { return .pass(String(format: "down=\(wentDown), back in %.1fs", took)) }
        let stuck = live.describe(alias)
        // Not back by itself: back as opening the Devices popup brings it (a status read), so the
        // cases after this one have their link.
        let read = await until(50, {
            live.net.readStatus()
            return live.onNet(alias)
        })
        return .fail("not back by itself in 60 s (down=\(wentDown) · \(stuck))" + (read.map { String(format: "; back %.1fs after a status read (Devices opened)", $0) } ?? "; not back after a status read either"))
    }

    // MARK: Files (the box's home is served; the run's folder under it)

    let dir = scratchPath + "/files" + tag
    let small = Data("korenet-live \(UUID().uuidString)\n".utf8)
    await suite.run("F1" + t, "files", "fs.mkdir + fs.list", owner: "Remote") {
        guard let link = link() else { return .fail("no link") }
        if case .failure(let why) = await link.makeFolder(dir) { return .fail("mkdir: \(why.message)") }
        guard case .success(let listing) = await link.list(scratchPath, hidden: true) else { return .fail("list refused") }
        return listing.entries.contains { $0.name == "files" + tag } ? .pass("\(listing.entries.count) entries") : .fail("not listed")
    }
    await suite.run("F2" + t, "files", "fs.write then fs.read: the same bytes", owner: "Remote") {
        guard let link = link() else { return .fail("no link") }
        if case .failure(let why) = await link.write(dir + "/a.txt", small, base: nil) { return .fail("write: \(why)") }
        guard case .success(let read) = await link.read(dir + "/a.txt", max: nil) else { return .fail("read refused") }
        return read.text.map { Data($0.utf8) } == small ? .pass() : .fail("read back differs")
    }
    await suite.run("F3" + t, "files", "fs.rename, fs.copy, fs.count", owner: "Remote") {
        guard let link = link() else { return .fail("no link") }
        if case .failure(let why) = await link.rename(dir + "/a.txt", to: dir + "/b.txt") { return .fail("rename: \(why.message)") }
        if case .failure(let why) = await link.copy(dir + "/b.txt", to: dir + "/c.txt", run: nil, resume: false) { return .fail("copy: \(why.message)") }
        guard case .success(let count) = await link.count(dir) else { return .fail("count refused") }
        return count.files == 2 ? .pass() : .fail("count \(count.files)")
    }
    await suite.run("F4" + t, "files", "fs.search (name and text)", owner: "Remote") {
        guard let link = link() else { return .fail("no link") }
        guard case .success(let byName) = await link.search(dir, "b.txt", text: false, max: 10, pages: nil) else { return .fail("name search refused") }
        guard case .success(let byText) = await link.search(dir, "korenet-live", text: true, max: 10, pages: nil) else { return .fail("text search refused") }
        return !byName.hits.isEmpty && !byText.hits.isEmpty ? .pass("\(byName.hits.count)/\(byText.hits.count) hits") : .fail("hits \(byName.hits.count)/\(byText.hits.count)")
    }
    await suite.run("F5" + t, "files", "fs.stat and fs.find (1.12)", owner: "Remote") {
        guard let link = link() else { return .fail("no link") }
        guard link.caps.contains(LinkFsOps.cap) else { return .skip("box without fsOps2") }
        guard case .success(let stat?) = await link.stat(dir) else { return .fail("stat refused") }
        guard case .success(let found?) = await link.find(dir) else { return .fail("find refused") }
        return found.count == 2 && stat.files == 2 ? .pass("free \(stat.free / 1_000_000) MB") : .fail("stat \(stat.files) find \(found.count)")
    }
    await suite.run("F6" + t, "files", "a 3 MB file written and read back in pieces (fs.read offset)", owner: "Remote", within: 90) {
        guard let link = link() else { return .fail("no link") }
        guard link.caps.contains(LinkFiles.bytesCap) else { return .skip("box without fsBytes") }
        var bytes = Data(count: 3 * 1024 * 1024)
        bytes.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, $0.count) }
        if case .failure(let why) = await link.write(dir + "/big.bin", bytes, base: nil) { return .fail("write: \(why)") }
        var got = Data()
        while got.count < bytes.count {
            guard case .success(let piece) = await link.bytes(dir + "/big.bin", offset: Int64(got.count), base: nil), !piece.data.isEmpty else { return .fail("piece at \(got.count) refused") }
            got.append(piece.data)
        }
        return got == bytes ? .pass() : .fail("bytes differ (\(got.count))")
    }
    await suite.run("F7" + t, "files", "fs.delete to the box's trash", owner: "Remote") {
        guard let link = link() else { return .fail("no link") }
        if case .failure(let why) = await link.trash(dir + "/c.txt") { return .fail(why.message) }
        guard case .success(let listing) = await link.list(dir, hidden: true) else { return .fail("list refused") }
        return listing.entries.contains { $0.name == "c.txt" } ? .fail("still there") : .pass()
    }

    // MARK: Folders, git, terminal

    await suite.run("W1" + t, "windows", "folder.add the run's folder, folders.list has it", owner: "Remote") {
        guard let link = link() else { return .fail("no link") }
        if case .failure(let why) = await link.addFolder(scratchPath) { return .fail(why.message) }
        return await link.listFolders().contains { $0.path == scratchPath } ? .pass() : .fail("not listed")
    }
    await suite.run("G1" + t, "git", "git.status: the repo's untracked file seen", owner: "Remote", within: 45) {
        guard let link = link() else { return .fail("no link") }
        guard link.caps.contains("git") else { return .skip("box without git") }
        let git = BoxGitStatus(root: scratchPath + "/repo", connection: link)
        git.visible = true
        defer { git.visible = false }
        // Keyed by the file's absolute path on the box.
        let file = scratchPath + "/repo/untracked.txt"
        guard await until(40, { git.state(of: file) != nil }) != nil else { return .fail("no status for untracked.txt") }
        return .pass("\(String(describing: git.state(of: file)!))")
    }
    await suite.run("T1" + t, "terminal", "pty: a shell answers in the folder, then closes", owner: "Remote", within: 45) {
        guard let link = link() else { return .fail("no link") }
        guard link.caps.contains("pty") else { return .skip("box without pty") }
        let pty = BoxPty(connection: link, cwd: scratchPath)
        var seen = ""
        var failed: String?
        pty.output = { data, _ in seen += String(decoding: data, as: UTF8.self) }
        pty.failed = { failed = $0 }
        pty.open()
        let marker = "kl\(Int.random(in: 1000...9999))"
        _ = await until(10, { !seen.isEmpty || failed != nil })
        pty.input(Data("echo \(marker)$((1+1)); pwd\n".utf8))
        let ok = await until(20, { seen.contains(marker + "2") }) != nil
        pty.close()
        if let failed { return .fail(failed) }
        return ok && seen.contains(scratchPath) ? .pass() : .fail("output: \(seen.suffix(160))")
    }

    // MARK: Chats

    await suite.run("C1" + t, "chats", "Claude chat (haiku) over the link: a turn answered", owner: "Remote", within: 150) {
        guard let link = link() else { return .fail("no link") }
        let chat = LinkChatBackend(connection: link, provider: .claude, folder: scratchPath, chatId: nil, making: .init(model: "haiku"))
        var answer = "", finished = false, refused: String?
        let reading = Task { @MainActor in
            for await event in chat.events {
                switch event {
                case .text(_, _, let text, _): answer += text
                case .turnFinished: finished = true
                case .notice(let line, isError: true): refused = line
                case .refused(_, let why): refused = "\(why)"
                default: break
                }
            }
        }
        defer { reading.cancel() }
        do {
            try await chat.start()
            _ = try await chat.send("Reply with the single word PONG and nothing else.", files: [], queued: nil, id: nil)
        } catch { return .fail("\(error)") }
        guard await until(140, { finished || refused != nil }) != nil else { return .fail("no turn end; answer so far “\(answer.prefix(80))”") }
        if let refused { return .fail(refused) }
        if let id = chat.sessionId { _ = await link.command { HostWire.command(id: $0, type: "chat.close", ["chatId": id, "force": true]) } }
        return answer.uppercased().contains("PONG") ? .pass("“\(answer.prefix(40))”") : .fail("answer “\(answer.prefix(80))”")
    }
    await suite.run("C2" + t, "chats", "Codex chat made and closed (no model call)", owner: "Remote", within: 60) {
        guard let link = link() else { return .fail("no link") }
        let made = await link.command { HostWire.command(id: $0, type: "chat.new", ["folder": scratchPath, "provider": "codex"]) }
        guard made.ok, let id = made.chatId else { return .fail(made.message ?? "refused") }
        let closed = await link.command { HostWire.command(id: $0, type: "chat.close", ["chatId": id, "force": true]) }
        return closed.ok ? .pass() : .fail("close: \(closed.message ?? "refused")")
    }
    await suite.run("H1" + t, "history", "History lists the folder's closed chats", owner: "Remote", within: 30) {
        guard let link = link() else { return .fail("no link") }
        let sessions = await link.closedChats(windowId: link.windowId(of: scratchPath))
        return sessions.isEmpty ? .fail("none listed") : .pass("\(sessions.count) listed")
    }

    // MARK: Accounts

    await suite.run("A1" + t, "accounts", "the box's Claude logins listed (account.list)", owner: "Remote", within: 30) {
        guard let link = link() else { return .fail("no link") }
        return await link.accounts.listClaude() ? .pass(link.accounts.line("claude").said ?? "listed") : .fail("not listed")
    }

    // MARK: Copies over KoreNet (rsync over a kore pipe)

    await suite.run("P1" + t, "copies", "a copy goes over a pipe, never SSH (BoxPipe usable)", owner: "Remote") {
        guard let link = link() else { return .fail("no link") }
        if !link.caps.contains(LinkPipe.cap) { return .fail(BoxPipe.missing(link) ?? "box without the pipe cap") }
        return BoxPipe.usable(link) ? .pass() : .fail("not usable: " + (SyncBox.box(link)?.noWay ?? live.describe(alias)))
    }
    for (id, megabytes) in [("P2", 20), ("P3", 200)] {
        await suite.run(id + t, "copies", "\(megabytes) MB to the box over the pipe\(megabytes > 100 ? ", stopped mid-way, then resumed" : ""), and back", owner: "Remote", within: 600) {
            guard let link = link(), let box = SyncBox.box(link) else { return .fail("no link") }
            guard box.overPipe else { return .fail("not over a pipe: " + (box.noWay ?? live.describe(alias))) }
            let local = runFolder.appendingPathComponent("copy-\(megabytes).bin")
            if !FileManager.default.fileExists(atPath: local.path) {
                FileManager.default.createFile(atPath: local.path, contents: nil)
                let handle = try? FileHandle(forWritingTo: local)
                for _ in 0..<megabytes {
                    var chunk = Data(count: 1 << 20)
                    chunk.withUnsafeMutableBytes { arc4random_buf($0.baseAddress!, $0.count) }
                    try? handle?.write(contentsOf: chunk)
                }
                try? handle?.close()
            }
            let remote = scratchPath + "/copy-\(megabytes).bin"
            let push = ["-a", "--partial", "--timeout=60"] + box.rsyncOptions(false) + [local.path, box.spec(remote)]
            let start = now()
            if megabytes > 100 {
                // Stopped two seconds in, as a link drop or Cancel would: the next run resumes.
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/rsync")
                process.arguments = push
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                try? process.run()
                try? await Task.sleep(for: .seconds(2))
                process.terminate()
                process.waitUntilExit()
            }
            let pushed = await SyncProcess.run("/usr/bin/rsync", ["-a", "--partial", "--timeout=60"] + box.rsyncOptions(false) + [local.path, box.spec(remote)])
            guard pushed.status == 0 else { return .fail("push \(pushed.status): \(pushed.said)") }
            let up = now() - start
            let back = runFolder.appendingPathComponent("back-\(megabytes).bin")
            try? FileManager.default.removeItem(at: back)
            let pulled = await SyncProcess.run("/usr/bin/rsync", ["-a", "--timeout=60"] + box.rsyncOptions(false) + [box.spec(remote), back.path])
            guard pulled.status == 0 else { return .fail("pull \(pulled.status): \(pulled.said)") }
            let same = (try? Data(contentsOf: local)).map { SHA256.hash(data: $0) } == (try? Data(contentsOf: back)).map { SHA256.hash(data: $0) }
            try? FileManager.default.removeItem(at: back)
            let path = pipePath()
            return same ? .pass(String(format: "up %.1fs (%.1f MB/s), round trip %.1fs · %@", up, Double(megabytes) / max(up, 0.01), now() - start, path)) : .fail("bytes differ · " + path)
        }
    }
}

/// A box whose kore-host takes no jobs (0.3.10): what this Kore says while it's linked, never SSH.
@MainActor
func olderBoxCases(_ suite: Suite, _ live: Live, alias: String) async {
    guard let link = live.link(alias), !link.caps.contains(JobWire.cap) else {
        await suite.run("O1", "upgrade", "older box (no jobs cap): needs-update lines", owner: "Remote") { .skip("the box takes jobs already") }
        return
    }
    let name = NodeNames.name(alias)
    await suite.run("O1", "upgrade", "older box: an install says it needs a kore-host update (no SSH)", owner: "Remote", within: 45) {
        let why = await BoxList.shared.install(.claude, on: alias)
        let line = why?.message ?? "installed (no line)"
        return line.contains("needs a kore-host update") ? .pass("“\(line)”") : .fail("“\(line)”")
    }
    await suite.run("O2", "upgrade", "older box: Update says it updates over KoreNet once this Kore is released", owner: "Remote", within: 60) {
        await BoxList.shared.act(.updateAnyway, on: alias)
        let status = BoxList.shared.box(alias)?.status
        let line: String = if case .failed(let words, _)? = status { words } else { "\(status.map { "\($0)" } ?? "-")" }
        return line.contains("updates over KoreNet once Kore") || line.contains("has the latest release") ? .pass("“\(line)”") : .fail("“\(line)” (\(name))")
    }
    await BoxList.shared.act(.checkAgain, on: alias)
}

/// host.job on a box that takes jobs: each job, and its refusals.
@MainActor
func jobCases(_ suite: Suite, _ live: Live, alias: String, gitName: String, gitEmail: String) async {
    func link() -> HostConnection? { live.link(alias) }
    await suite.run("J1", "jobs", "host.job detect: the machine found over KoreNet", owner: "Remote", within: 60) {
        guard let link = link() else { return .fail("no link") }
        guard let result = await link.job(.init(id: "", job: .detect, deep: true)) else { return .fail("no answer") }
        guard result.ok, let machine = BoxMachine.parse(result.output) else { return .fail("status \(result.status): \(result.lastLine)") }
        return .pass("\(machine.platform ?? "?") · \(machine.versions.keys.sorted().joined(separator: ","))")
    }
    await suite.run("J2", "jobs", "Check again / detect through the box list: Ready, the machine fresh", owner: "Remote", within: 60) {
        let found = await BoxList.shared.detect(alias)
        return found != nil ? .pass() : .fail(BoxList.shared.box(alias).map { "\($0.status)" } ?? "-")
    }
    await suite.run("J3", "jobs", "host.job git: the same identity set again (no change)", owner: "Remote", within: 60) {
        guard !gitName.isEmpty || !gitEmail.isEmpty else { return .skip("no git identity there to set again") }
        let why = await BoxList.shared.setGitIdentity(name: gitName.isEmpty ? nil : gitName, email: gitEmail.isEmpty ? nil : gitEmail, on: alias)
        return why == nil ? .pass() : .fail(why!.message)
    }
    await suite.run("J4", "jobs", "host.job tool: an unknown tool refused", owner: "Remote", within: 30) {
        guard let link = link() else { return .fail("no link") }
        guard let result = await link.job(.init(id: "", job: .tool, name: "korenet-live-no-such-tool")) else { return .fail("no answer") }
        return result.refused == true ? .pass("“\(result.lastLine)”") : .fail("status \(result.status): \(result.lastLine)")
    }
    await suite.run("J5", "jobs", "host.job agent: an unknown CLI refused", owner: "Remote", within: 30) {
        guard let link = link() else { return .fail("no link") }
        guard let result = await link.job(.init(id: "", job: .agent, name: "nope")) else { return .fail("no answer") }
        return result.refused == true ? .pass("“\(result.lastLine)”") : .fail("status \(result.status): \(result.lastLine)")
    }
    await suite.run("J6", "jobs", "host.job agent claude/codex, tool install, upgrade --relogin", owner: "Remote") {
        .skip("changes the box's CLIs or signs its tailnet out: needs the owner's yes (KORE_LIVE_INSTALLS=1, not built yet)")
    }
    await suite.run("J7", "jobs", "a phone or lower grant refused; a second install while one runs", owner: "Remote") {
        .skip("needs a second device identity / a long install: not built yet")
    }
}
/// The last `pipe path` line in hosts.log (`reason=direct`, or relayed by DERP), as the pipe's start read it.
@MainActor func pipePath() -> String {
    let log = (try? String(contentsOf: KoreFolders.logs.appendingPathComponent("hosts.log"), encoding: .utf8)) ?? ""
    guard let line = log.split(separator: "\n").last(where: { $0.contains(" pipe path ") }), let at = line.range(of: "reason=") else { return "pipe path: not logged" }
    return "pipe path: " + line[at.upperBound...]
}
#endif
