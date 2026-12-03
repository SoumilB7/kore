import Foundation
import KoreCore
import LinkProtocol
#if canImport(Darwin)
import Darwin
#elseif canImport(Glibc)
import Glibc
#elseif canImport(Musl)
import Musl
#endif

/// A Mac's files coming in for an update (`from: mac`): the three, one at a time, each in order.
struct UpdateReceive {
    var id: String
    var client: LinkClient
    var by: String
    var names: [String]
    var index = 0
    var offset = 0
    /// A Mac's own build (`host.update.push`): what it says it is, and its bytes' SHA-256 once
    /// the first piece said it.
    var push: Pushed?

    struct Pushed {
        var version: String
        var commit: String?
        var downgrade: Bool
        var sha256: String?
    }
}

/// The daemon's side of updates (phase 19): `chats.state` for `kore-host update` to see an idle
/// box, a Mac's "Keep boxes updated" (`host.keep`) kept for `status`, and a Mac's `host.update`
/// run as `kore-host update --by <Mac>` in its own session, so the restart it ends with doesn't
/// take it down halfway.
extension HostDaemon {
    /// `<working> <open>` into `chats.state`, only when it changed.
    func noteChats() {
        let now = [chats.filter(\.running).count, chats.filter(\.cliRunning).count]
        guard now != chatsNoted else { return }
        chatsNoted = now
        try? HostPaths.privateFile(Data("\(now[0]) \(now[1])\n".utf8), to: paths.chatsState)
    }

    /// `host.keep{on, by}`: the Mac whose setting keeps this box current, or none.
    func updateKeep(_ data: Data, from client: LinkClient) {
        guard let keep = try? JSONDecoder().decode(UpdateWire.Keep.self, from: data) else { return }
        guard client.current() == .full, !client.isPhone else { return client.denied(UpdateWire.keep) }
        var state = UpdateState.load(paths)
        if keep.on {
            state.keptBy = Self.oneLine(keep.by)
            state.keptAt = now()
        } else if state.keptBy == Self.oneLine(keep.by) {
            state.keptBy = nil
            state.keptAt = nil
        }
        state.save(paths)
    }

    /// `host.update{version, by}`: refused while a chat works here or another update runs;
    /// otherwise `kore-host update --by` runs apart, and only its failure is answered (a success
    /// restarts this daemon: links hear `bye restart`). With `from: mac` the files come from the
    /// Mac first (`receive`).
    func updateNow(_ data: Data, from client: LinkClient) {
        guard let ask = try? JSONDecoder().decode(UpdateWire.Update.self, from: data) else { return }
        func answer(_ outcome: UpdateWire.Result.Outcome, _ line: String) {
            client.sendRaw(StreamWire.encode(UpdateWire.Result(id: ask.id, outcome: outcome, line: line)))
        }
        guard client.current() == .full, !client.isPhone else {
            client.denied(UpdateWire.update)
            return answer(.failed, "Updating this box needs a Mac with full control.")
        }
        let working = chats.filter(\.running).count
        if working > 0 { return answer(.busy, working == 1 ? "1 chat is working" : "\(working) chats are working") }
        // Never down, nor sideways: a dev build as new as the release stays.
        if !ReleaseManifest.newer(ask.version, than: Self.version) { return answer(.current, "kore-host \(Self.version) is current") }
        guard updating == nil, receiving == nil else { return answer(.busy, "an update is already running") }
        let by = Self.oneLine(ask.by)
        if ask.from == UpdateWire.fromMac { return receive(ask, by: by, from: client) }
        HostJournal.note("update asked", ["to": ask.version, "by": by])
        guard runUpdate(["update", "--by", by], id: ask.id, client: client, online: true) else { return answer(.failed, "couldn't start kore-host update") }
        answer(.started, "updating to \(ask.version)")
    }

    /// `kore-host update …` apart from this process. Only a failure comes back: on success the
    /// restart ends this process first. `online`: a GitHub that can't be reached is `offline`, so
    /// the Mac sends the files instead.
    private func runUpdate(_ arguments: [String], id: String, client: LinkClient, online: Bool) -> Bool {
        let out = paths.runtime.appendingPathComponent("update.out")
        guard let pid = updateSpawn(arguments, out) else { return false }
        updating = (id, client)
        let asset = updateAsset, inbox = updateInbox
        Thread.detachNewThread { [weak self] in
            var status: Int32 = 0
            while waitpid(pid, &status, 0) < 0 && errno == EINTR {}
            let said = (try? String(contentsOf: out, encoding: .utf8)) ?? ""
            let error = said.split(separator: "\n").last { $0.hasPrefix("error: ") }.map { String($0.dropFirst(7)) }
            let code = status
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, let asked = self.updating else { return }
                    self.updating = nil
                    let ok = code == 0
                    HostJournal.note(ok ? "update done" : "update failed", ["reason": ok ? nil : error ?? "exit \(code)"])
                    if !online { try? FileManager.default.removeItem(at: inbox) }
                    guard !ok else { return }
                    let offline = online && error?.hasPrefix("can't reach ") == true
                    let result = UpdateWire.Result(
                        id: asked.id, outcome: offline ? .offline : .failed, line: error ?? "the update didn't finish", asset: offline ? asset : nil)
                    asked.client.sendRaw(StreamWire.encode(result))
                }
            }
        }
        return true
    }

    /// `host.update.push`: a full-grant Mac's own kore-host build (never a phone's, never a lesser
    /// grant's), unsigned: refused while a chat works here or another update runs, and when it's
    /// older than this one unless the owner picked that (`downgrade`). Its bytes come over the
    /// link as a release's would (`host.update.get` for `kore-host-<platform>`), then `kore-host
    /// update --unsigned` checks them against the first piece's SHA-256, runs the new one before
    /// the swap, keeps this one beside it and restarts. Audited here as asked and as swapped.
    func updatePush(_ data: Data, from client: LinkClient) {
        guard let push = try? JSONDecoder().decode(UpdateWire.Push.self, from: data) else { return }
        func answer(_ outcome: UpdateWire.Result.Outcome, _ line: String) {
            client.sendRaw(StreamWire.encode(UpdateWire.Result(id: push.id, outcome: outcome, line: line)))
        }
        let by = Self.oneLine(push.by), version = Self.oneLine(push.version), commit = push.commit.map(Self.oneLine)
        guard client.current() == .full, client.device?.kind != .phone else {
            client.denied(UpdateWire.push)
            return answer(.failed, "Putting a build on this box needs a Mac with full control.")
        }
        guard !version.isEmpty, version.allSatisfy({ $0.isNumber || $0 == "." }) else { return answer(.failed, "that build has no version") }
        let working = chats.filter(\.running).count
        if working > 0 { return answer(.busy, working == 1 ? "1 chat is working" : "\(working) chats are working") }
        if ReleaseManifest.newer(Self.version, than: version), push.downgrade != true {
            return answer(.older, "kore-host \(Self.version) here is newer than \(version)")
        }
        guard updating == nil, receiving == nil else { return answer(.busy, "an update is already running") }
        let files = FileManager.default
        try? files.removeItem(at: updateInbox)
        guard (try? files.createDirectory(at: updateInbox, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])) != nil else {
            return answer(.failed, "no room for the update")
        }
        HostJournal.audit("update push", [
            "device": client.deviceId.map { $0.uuidString.lowercased() }, "by": by, "from": Self.version, "to": version, "commit": commit,
            "downgrade": push.downgrade == true ? "1" : nil,
        ])
        receiving = UpdateReceive(
            id: push.id, client: client, by: by, names: ["kore-host-\(HostUpdate.platform)"],
            push: .init(version: version, commit: commit, downgrade: push.downgrade == true))
        answer(.started, "updating to \(version) from \(by)")
        askPiece()
    }

    /// The Mac holds the release (the box couldn't reach GitHub): its three files come over the
    /// link into `updateInbox`, one piece at a time, then `kore-host update --file` checks them.
    private func receive(_ ask: UpdateWire.Update, by: String, from client: LinkClient) {
        let files = FileManager.default
        try? files.removeItem(at: updateInbox)
        guard (try? files.createDirectory(at: updateInbox, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])) != nil else {
            return client.sendRaw(StreamWire.encode(UpdateWire.Result(id: ask.id, outcome: .failed, line: "no room for the update")))
        }
        receiving = UpdateReceive(id: ask.id, client: client, by: by, names: ["SHA256SUMS", "SHA256SUMS.sig", updateAsset])
        HostJournal.note("update asked", ["to": ask.version, "by": by, "from": "mac"])
        client.sendRaw(StreamWire.encode(UpdateWire.Result(id: ask.id, outcome: .started, line: "updating to \(ask.version) from \(by)")))
        askPiece()
    }

    private func askPiece() {
        guard let at = receiving else { return }
        at.client.sendRaw(StreamWire.encode(UpdateWire.Get(id: at.id, name: at.names[at.index], offset: at.offset)))
    }

    /// The most a Mac may send for one file.
    static let updateFileMax = 256 * 1024 * 1024

    /// `host.update.piece`: the next piece of the file asked for, or the update stops.
    func updatePiece(_ data: Data, from client: LinkClient) {
        guard let piece = try? JSONDecoder().decode(UpdateWire.Piece.self, from: data),
              var at = receiving, at.id == piece.id, at.client === client
        else { return }
        func fail(_ line: String) {
            receiving = nil
            try? FileManager.default.removeItem(at: updateInbox)
            HostJournal.note("update failed", ["reason": line])
            client.sendRaw(StreamWire.encode(UpdateWire.Result(id: at.id, outcome: .failed, line: line)))
        }
        let name = at.names[at.index]
        guard piece.name == name, piece.offset == at.offset else { return fail("\(at.by) sent \(piece.name) out of order") }
        guard piece.total > 0 else { return fail("\(at.by) has no \(name) to send") }
        // A pushed build's whole-file SHA-256 comes on its first piece, and only then.
        if at.push != nil, at.offset == 0 {
            guard let sha = piece.sha256?.lowercased(), sha.count == 64, sha.allSatisfy(\.isHexDigit) else { return fail("\(at.by) sent no checksum for its build") }
            at.push?.sha256 = sha
        }
        guard piece.total <= Self.updateFileMax, let bytes = Data(base64Encoded: piece.data), !bytes.isEmpty, bytes.count <= UpdateWire.pieceSize,
              at.offset + bytes.count <= piece.total
        else { return fail("a bad piece of \(name) from \(at.by)") }
        let file = updateInbox.appendingPathComponent(name)
        do {
            if at.offset == 0 { guard FileManager.default.createFile(atPath: file.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw CocoaError(.fileWriteUnknown) } }
            let handle = try FileHandle(forWritingTo: file)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: bytes)
        } catch {
            return fail("couldn't write \(name) here")
        }
        at.offset += bytes.count
        if at.offset == piece.total {
            at.index += 1
            at.offset = 0
        }
        guard at.index == at.names.count else {
            receiving = at
            return askPiece()
        }
        receiving = nil
        if let push = at.push, let sha = push.sha256 {
            let file = updateInbox.appendingPathComponent(at.names[0]).path
            let arguments = ["update", "--unsigned", file, "--want", push.version, "--sha256", sha, "--by", at.by]
                + (push.commit.map { ["--commit", $0] } ?? []) + (push.downgrade ? ["--downgrade"] : [])
                + (client.deviceId.map { ["--device", $0.uuidString.lowercased()] } ?? [])
            guard runUpdate(arguments, id: at.id, client: client, online: false) else { return fail("couldn't start kore-host update") }
            return
        }
        let asset = updateInbox.appendingPathComponent(updateAsset).path
        guard runUpdate(["update", "--file", asset, "--by", at.by], id: at.id, client: client, online: false) else { return fail("couldn't start kore-host update") }
    }

    /// The unsigned build running here (`host.update.push`) when the device that pushed it is no
    /// longer in the book (removed on a Mac, or here): the latest signed release goes in its place,
    /// now (`update --force --now`), once per daemon. Checked at start and after each book change.
    /// The build itself does this, so it holds for an honest build only: what a hostile one does
    /// can't be checked from inside it, and the owner's Devices shows "unsigned build" meanwhile.
    package func dropRevokedBuild() {
        guard droppingBuild == false, updating == nil, receiving == nil else { return }
        let state = UpdateState.load(paths)
        guard state.unsignedBy(current: Self.version) != nil, let id = state.pushed?.device.flatMap(UUID.init(uuidString:)) else { return }
        guard (try? devices.book.record(id)) == nil, (try? devices.book.read()) != nil else { return }
        droppingBuild = true
        HostJournal.audit("unsigned dropped", ["device": id.uuidString.lowercased(), "by": state.pushed?.by, "build": Self.version])
        _ = updateSpawn(["update", "--force", "--now", "--by", "a release (\(state.pushed?.by ?? "its Mac") was removed)"], paths.runtime.appendingPathComponent("update.out"))
    }

    /// A link gone: the files it was sending stop.
    func updateEnded(_ connection: LinkClient) {
        guard receiving?.client === connection else { return }
        receiving = nil
        try? FileManager.default.removeItem(at: updateInbox)
    }

    /// Runs `executable` with `arguments` in a new session: stdin from /dev/null, stdout to `out`,
    /// stderr the daemon's own (the journal). Its pid, or nil when it couldn't start.
    package nonisolated static func spawnDetached(_ executable: String, _ arguments: [String], out: URL) -> pid_t? {
        #if canImport(Darwin)
        var actions: posix_spawn_file_actions_t?
        var attr: posix_spawnattr_t?
        #else
        var actions = posix_spawn_file_actions_t()
        var attr = posix_spawnattr_t()
        #endif
        posix_spawn_file_actions_init(&actions)
        posix_spawnattr_init(&attr)
        defer {
            posix_spawn_file_actions_destroy(&actions)
            posix_spawnattr_destroy(&attr)
        }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, out.path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        // The daemon ignores SIGTERM, SIGINT, SIGHUP, SIGUSR1 and SIGPIPE (it handles them itself),
        // and an ignored signal stays ignored across exec: the update, and the systemctl it runs,
        // would outlive systemd's stop of the unit until its SIGKILL (0.3.10b U5). Defaults again,
        // none blocked.
        var defaults = sigset_t()
        sigemptyset(&defaults)
        for signal: Int32 in 1..<32 where signal != SIGKILL && signal != SIGSTOP { sigaddset(&defaults, signal) }
        posix_spawnattr_setsigdefault(&attr, &defaults)
        var unblocked = sigset_t()
        sigemptyset(&unblocked)
        posix_spawnattr_setsigmask(&attr, &unblocked)
        let signals = POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK
        #if canImport(Darwin)
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID | signals))
        #else
        posix_spawnattr_setflags(&attr, Int16(0x80 | signals))  // POSIX_SPAWN_SETSID, glibc's and musl's
        #endif
        let argv = ([executable] + arguments).map { strdup($0) } + [nil]
        let envp = ProcessInfo.processInfo.environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { for arg in argv + envp { free(arg) } }
        var pid: pid_t = 0
        return posix_spawn(&pid, executable, &actions, &attr, argv, envp) == 0 ? pid : nil
    }

    /// A Mac's name as the box shows it: one line, not too long.
    nonisolated static func oneLine(_ text: String) -> String {
        String(text.filter { !$0.isNewline && $0 != "\t" }.prefix(64))
    }
}
