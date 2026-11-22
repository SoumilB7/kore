import Foundation
import KoreCore
import LinkProtocol
import Observation

/// "Keep boxes updated" (phase 19), on by default: a box on an older kore-host than the latest
/// release this Mac found is asked to update itself (`host.update`) once no chat works there. The
/// box downloads and checks the release, swaps itself in and restarts; links come back by
/// themselves. A box that can't reach GitHub says `offline`: this Mac downloads the release,
/// checks it, and the box pulls it over the link (`host.update.get`). A box as new or newer (a
/// dev build) is never asked. A box hears the setting (`host.keep`) at each link-up, for its
/// `kore-host status`. The SSH Update (BoxSetup with a BoxHostBuild) stays the dev Mac's way.
@MainActor @Observable
package final class BoxUpdates {
    package static let shared = BoxUpdates()
    package static let keepKey = "keepBoxesUpdated"
    /// A box asked for a version isn't asked again for it sooner than this.
    nonisolated package static let retryAfter: TimeInterval = 30 * 60
    /// An update that hasn't come back by then (a box that never restarted) stops showing.
    nonisolated package static let workingFor: TimeInterval = 10 * 60
    /// "updated to 0.3.1" stays on the row this long.
    nonisolated package static let shownFor: Duration = .seconds(5)

    let defaults: UserDefaults
    /// The latest release this Mac found (Updater's check); nil until one was found. Linked
    /// boxes are considered again when it changes.
    package var latest: String? {
        didSet { if latest != oldValue { considerAll() } }
    }
    /// Each box's update as Devices shows it, by alias.
    package private(set) var work: [String: Work] = [:]
    /// Each box's last answer to an update (a refusal or failure says why), by alias.
    package private(set) var said: [String: UpdateWire.Result] = [:]
    @ObservationIgnored package var now: () -> Date = Date.init
    @ObservationIgnored package var sleep: @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    /// What this Mac is called on a box ("Soumil's MacBook Air").
    @ObservationIgnored package var macName: () -> String = { BoxUpdates.computerName() }
    /// This Kore's version and source commit, and its kore-host for a box's platform: what the
    /// setting pushes when nothing released is as new (tests: theirs).
    @ObservationIgnored package var mine: () -> String? = { HostWire.appVersion }
    @ObservationIgnored package var mineCommit: () -> String? = { BoxHostBuild.here.commit }
    @ObservationIgnored package var mineBinary: @Sendable (String) async throws -> (url: URL, temporary: Bool) = { platform in
        try await BoxBinary.local(BoxBinary.Request(platform: platform))
    }
    /// Downloads a release file to a local file (tests: a fake).
    @ObservationIgnored package var download: @Sendable (URL, URL) async throws -> Void = BoxUpdates.fetch
    /// A release's folder online, by version (KORE_RELEASE_URL for a rehearsal's).
    @ObservationIgnored package var releaseBase: (String) -> String = { version in
        ProcessInfo.processInfo.environment["KORE_RELEASE_URL"] ?? "https://github.com/SoumilB7/kore/releases/download/v\(version)"
    }
    /// The release key the files must be signed with.
    @ObservationIgnored package var releaseKey = KoreReleaseKey.base64
    /// Where this Mac keeps a release for boxes that can't reach GitHub, a folder per version.
    @ObservationIgnored package var folder = KoreFolders.caches.appendingPathComponent("box-release", isDirectory: true)
    /// Each box's last ask: the version and when.
    @ObservationIgnored private(set) var asked: [String: (version: String, at: Date)] = [:]
    /// The boxes linked now, as each link sees them.
    @ObservationIgnored private var links: [String: @MainActor () -> Box?] = [:]
    /// Updates this Mac sends the files for, by id: the folder the box pulls them from.
    @ObservationIgnored private(set) var serving: [String: (folder: URL, names: Set<String>)] = [:]
    /// This Mac's own builds it pushes (`host.update.push`), by id.
    @ObservationIgnored private(set) var pushes: [String: Pushing] = [:]

    /// A push under way: the box, the version, how to get this Mac's build for a platform, and
    /// the build once got (its SHA-256 and size, sent with the first piece).
    package struct Pushing {
        var alias: String
        var version: String
        var binary: @Sendable (String) async throws -> (url: URL, temporary: Bool)
        var file: (url: URL, temporary: Bool, sha256: String, size: Int)?
    }

    /// The platforms a box may ask this Mac's build for.
    nonisolated static let platforms: Set<String> = ["linux-x86_64", "linux-aarch64", "macos-arm64", "macos-x86_64"]

    package init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// A box's update: the version it's going to, since when, and when it came back on it.
    package struct Work: Equatable, Sendable {
        package var to: String
        package var since: Date
        package var done: Date?
    }

    /// The setting, kept in this Mac's defaults. Linked boxes hear it at once.
    package var keep: Bool {
        get {
            access(keyPath: \.keep)
            return defaults.object(forKey: Self.keepKey) as? Bool ?? true
        }
        set {
            withMutation(keyPath: \.keep) { defaults.set(newValue, forKey: Self.keepKey) }
            for box in linked() where box.caps.contains(UpdateWire.cap) { _ = box.send(StreamWire.encode(UpdateWire.Keep(on: newValue, by: macName()))) }
            considerAll()
        }
    }

    /// What a link to a box knows: its alias, its kore-host version and caps, and whether a chat
    /// works there. `send` posts one message on the link; `fresh` reads the link again later.
    package struct Box {
        package var alias: String
        package var version: String
        package var caps: [String]
        package var working: Bool
        package var send: @MainActor (Data) -> Bool
        package var fresh: (@MainActor () -> Box?)?

        package init(
            alias: String, version: String, caps: [String], working: Bool, send: @escaping @MainActor (Data) -> Bool, fresh: (@MainActor () -> Box?)? = nil
        ) {
            self.alias = alias
            self.version = version
            self.caps = caps
            self.working = working
            self.send = send
            self.fresh = fresh
        }
    }

    /// A full link came up: the box hears the setting, then is asked to update when it should.
    package func linkedUp(_ box: Box) {
        if let fresh = box.fresh { links[box.alias] = fresh }
        settle(box)
        guard box.caps.contains(UpdateWire.cap) else { return }
        _ = box.send(StreamWire.encode(UpdateWire.Keep(on: keep, by: macName())))
        consider(box)
    }

    /// The box's chats changed (a turn ended): asked when it should be, over the link: the
    /// latest release, or this Mac's own build when nothing released is as new (the owner,
    /// 0.3.10: never SSH).
    package func consider(_ box: Box) {
        guard let version = due(box) else {
            if let version = pushDue(box) { _ = push(box, version: version, commit: mineCommit(), binary: mineBinary) }
            return
        }
        guard box.send(StreamWire.encode(UpdateWire.Update(id: "upd-\(UUID().uuidString.prefix(8))", version: version, by: macName()))) else { return }
        asked[box.alias] = (version, now())
        HostLog.note(box.alias, "update asked", "\(box.version) → \(version)")
    }

    /// The version to ask `box` for now, or nil: the setting is on, the box takes `host.update`,
    /// is older than the latest release (a dev build as new or newer never is), no chat works
    /// there, no update runs there, and it wasn't just asked.
    package func due(_ box: Box) -> String? {
        guard keep, let latest, box.caps.contains(UpdateWire.cap), !box.working else { return nil }
        guard ReleaseManifest.newer(latest, than: box.version) else { return nil }
        if let running = work[box.alias], running.done == nil { return nil }
        if let last = asked[box.alias], last.version == latest, now().timeIntervalSince(last.at) < Self.retryAfter { return nil }
        return latest
    }

    /// The version to push `box` now, or nil: the setting is on, the box takes a pushed build, is
    /// older than this Kore, nothing released is as new as this Kore (that goes as a release),
    /// no chat works there, no update runs there, and it wasn't just pushed. Never older.
    package func pushDue(_ box: Box) -> String? {
        guard keep, box.caps.contains(UpdateWire.pushCap), !box.working, let mine = mine(), ReleaseManifest.newer(mine, than: box.version) else { return nil }
        if let latest, !ReleaseManifest.newer(mine, than: latest) { return nil }
        if let running = work[box.alias], running.done == nil { return nil }
        if let last = asked[box.alias], last.version == mine, now().timeIntervalSince(last.at) < Self.retryAfter { return nil }
        return mine
    }

    /// What Update pressed on a box linked over KoreNet did: asked for `version` (the latest
    /// release), or nothing newer is released than the box has (`mine`: this Kore's, which
    /// goes as a push before its release), or the link didn't take the ask.
    package enum Asked: Equatable, Sendable {
        case asked(String)
        case notReleased(mine: String?)
        case unsent
    }

    /// Update pressed on a box whose link is on KoreNet (0.3.10: it went over SSH, which the box
    /// may not answer): the latest release asked for now, whatever the setting and the retry
    /// wait say. The box fetches it, or says `offline` and pulls this Mac's checked copy. It
    /// runs on its row ("Updating…") from now; its answer is in `said`.
    package func askNow(_ box: Box, mine: String? = HostWire.appVersion) -> Asked {
        guard box.caps.contains(UpdateWire.cap), let latest, ReleaseManifest.newer(latest, than: box.version) else { return .notReleased(mine: mine) }
        if let fresh = box.fresh { links[box.alias] = fresh }
        said[box.alias] = nil
        guard box.send(StreamWire.encode(UpdateWire.Update(id: "upd-\(UUID().uuidString.prefix(8))", version: latest, by: macName()))) else { return .unsent }
        asked[box.alias] = (latest, now())
        work[box.alias] = Work(to: latest, since: now())
        HostLog.note(box.alias, "update asked", "\(box.version) → \(latest) (Update)")
        return .asked(latest)
    }

    /// Update pressed on a box whose link is on KoreNet while nothing released is as new as this
    /// Kore (the owner's OK, 2026-11-28): this Mac's own kore-host `version` pushed over the link
    /// (`host.update.push`), unsigned, to a box that takes it (a full grant). The box asks for
    /// its platform's build and checks it, runs it, keeps its old one, restarts. `downgrade`: the
    /// owner picked an older build than the box's. Audited here as pushed; false: not sent.
    package func push(
        _ box: Box, version: String, commit: String?, downgrade: Bool = false,
        binary: @escaping @Sendable (String) async throws -> (url: URL, temporary: Bool)
    ) -> Bool {
        guard box.caps.contains(UpdateWire.pushCap) else { return false }
        if let fresh = box.fresh { links[box.alias] = fresh }
        said[box.alias] = nil
        let id = "push-\(UUID().uuidString.prefix(8))"
        pushes[id] = Pushing(alias: box.alias, version: version, binary: binary)
        guard box.send(StreamWire.encode(UpdateWire.Push(id: id, version: version, commit: commit, by: macName(), downgrade: downgrade ? true : nil))) else {
            pushes[id] = nil
            return false
        }
        asked[box.alias] = (version, now())
        work[box.alias] = Work(to: version, since: now())
        HostLog.note(box.alias, "audit update pushed", "\(box.version) → \(version) · commit \(commit ?? "unknown")" + (downgrade ? " · downgrade, the owner's pick" : ""))
        return true
    }

    /// Whether `id` is one of this Mac's pushes (its pieces come from `pushPiece`).
    package func isPush(_ id: String) -> Bool { pushes[id] != nil }

    /// `host.update.get` for a push: this Mac's build for the platform the box asked for
    /// (`kore-host-<platform>`), got once, a piece at a time; the first carries its SHA-256.
    /// `total` 0 when there's no such build to send (the box stops and says so).
    package func pushPiece(_ get: UpdateWire.Get) async -> UpdateWire.Piece {
        let none = UpdateWire.Piece(id: get.id, name: get.name, offset: get.offset, total: 0, data: "")
        guard let pushing = pushes[get.id], get.name.hasPrefix("kore-host-") else { return none }
        let platform = String(get.name.dropFirst("kore-host-".count))
        guard Self.platforms.contains(platform) else { return none }
        var file = pushing.file
        if file == nil {
            do {
                let got = try await pushing.binary(platform)
                let sha = try ReleaseManifest.sha256(got.url)
                let size = (try? got.url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
                guard pushes[get.id] != nil else {
                    if got.temporary { try? FileManager.default.removeItem(at: got.url) }
                    return none
                }
                file = (got.url, got.temporary, sha, size)
                pushes[get.id]?.file = file
            } catch {
                HostLog.note(pushing.alias, "update push failed", "no \(platform) build here: \(error)")
                endPushes(pushing.alias)
                return none
            }
        }
        guard let file, file.size > 0, get.offset >= 0, get.offset < file.size, let handle = try? FileHandle(forReadingFrom: file.url) else { return none }
        defer { try? handle.close() }
        guard (try? handle.seek(toOffset: UInt64(get.offset))) != nil, let data = try? handle.read(upToCount: min(UpdateWire.pieceSize, file.size - get.offset)) else { return none }
        return UpdateWire.Piece(id: get.id, name: get.name, offset: get.offset, total: file.size, data: data.base64EncodedString(), sha256: get.offset == 0 ? file.sha256 : nil)
    }

    /// A box's pushes end (it answered, or came back on the build): a build got for them goes.
    private func endPushes(_ alias: String) {
        for (id, pushing) in pushes where pushing.alias == alias {
            if let file = pushing.file, file.temporary { try? FileManager.default.removeItem(at: file.url) }
            pushes[id] = nil
        }
    }

    /// The box's answer: `started` shows on its row; `offline` gets the files from this Mac; busy
    /// waits for the next idle chat, the rest for the retry.
    package func answered(_ alias: String, _ result: UpdateWire.Result) {
        HostLog.note(alias, "update \(result.outcome.rawValue)", result.line)
        said[alias] = result
        switch result.outcome {
        case .started:
            // Twice when the files come from this Mac: the row runs from the first.
            if let to = asked[alias]?.version { work[alias] = Work(to: to, since: work[alias].flatMap { $0.done == nil ? $0.since : nil } ?? now()) }
        case .offline:
            guard let to = asked[alias]?.version, let asset = result.asset else { return work[alias] = nil }
            Task { await sendFiles(alias, version: to, asset: asset) }
        case .busy:
            asked[alias] = nil
            work[alias] = nil
            endPushes(alias)
        case .current, .failed, .older, .unknown:
            work[alias] = nil
            endPushes(alias)
        }
    }

    // MARK: The Mac's copy

    /// The release `version` here (downloaded once, checked against the release key), then the
    /// box asked again to pull it from this Mac.
    func sendFiles(_ alias: String, version: String, asset: String) async {
        guard Self.isAsset(asset) else { return work[alias] = nil }
        let here = folder.appendingPathComponent(version, isDirectory: true)
        let names = ["SHA256SUMS", "SHA256SUMS.sig", asset]
        // One release kept: an older one's folder goes.
        for old in (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [] where old.lastPathComponent != version {
            try? FileManager.default.removeItem(at: old)
        }
        do {
            try FileManager.default.createDirectory(at: here, withIntermediateDirectories: true)
            for name in names where !FileManager.default.fileExists(atPath: here.appendingPathComponent(name).path) {
                guard let url = URL(string: releaseBase(version) + "/" + name) else { throw ReleaseError.missing(name) }
                let part = here.appendingPathComponent(name + ".part")
                try? FileManager.default.removeItem(at: part)
                try await download(url, part)
                try FileManager.default.moveItem(at: part, to: here.appendingPathComponent(name))
            }
            let manifest = try ReleaseManifest.verified(
                sums: Data(contentsOf: here.appendingPathComponent("SHA256SUMS")), signature: Data(contentsOf: here.appendingPathComponent("SHA256SUMS.sig")),
                key: releaseKey)
            guard manifest.version == version else { throw ReleaseError.malformed("SHA256SUMS is \(manifest.version), not \(version)") }
            try manifest.check(here.appendingPathComponent(asset), as: asset)
        } catch {
            // A copy that doesn't check out is never kept, nor sent.
            try? FileManager.default.removeItem(at: here)
            HostLog.note(alias, "update copy failed", "\(error)")
            work[alias] = nil
            return
        }
        guard let box = links[alias]?(), !box.working else { return work[alias] = nil }
        let id = "upd-\(UUID().uuidString.prefix(8))"
        serving[id] = (here, Set(names))
        guard box.send(StreamWire.encode(UpdateWire.Update(id: id, version: version, by: macName(), from: UpdateWire.fromMac))) else {
            serving[id] = nil
            return work[alias] = nil
        }
        HostLog.note(alias, "update sent from this Mac", version)
    }

    /// `host.update.get`: the piece asked for, or `total` 0 when this Mac has no such file for it.
    package func piece(_ get: UpdateWire.Get) -> UpdateWire.Piece {
        let none = UpdateWire.Piece(id: get.id, name: get.name, offset: get.offset, total: 0, data: "")
        guard let served = serving[get.id], served.names.contains(get.name) else { return none }
        let url = served.folder.appendingPathComponent(get.name)
        guard let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size > 0,
              get.offset >= 0, get.offset < size, let handle = try? FileHandle(forReadingFrom: url)
        else { return none }
        defer { try? handle.close() }
        guard (try? handle.seek(toOffset: UInt64(get.offset))) != nil, let data = try? handle.read(upToCount: min(UpdateWire.pieceSize, size - get.offset)) else { return none }
        return UpdateWire.Piece(id: get.id, name: get.name, offset: get.offset, total: size, data: data.base64EncodedString())
    }

    /// "kore-host-linux-x86_64.xz": the only kind of name a box may ask this Mac to fetch.
    static func isAsset(_ name: String) -> Bool {
        name.hasPrefix("kore-host-") && name.hasSuffix(".xz") && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) }
    }

    // MARK: Rows

    /// A link up again: a box on the version it went to is done (shown a moment); one that
    /// didn't get there in time stops showing.
    private func settle(_ box: Box) {
        guard let running = work[box.alias], running.done == nil else { return }
        if !ReleaseManifest.newer(running.to, than: box.version) {
            let at = now()
            work[box.alias]?.done = at
            for (id, served) in serving where served.folder.lastPathComponent == running.to { serving[id] = nil }
            endPushes(box.alias)
            HostLog.note(box.alias, "updated", box.version)
            Task { [weak self, sleep, alias = box.alias] in
                await sleep(Self.shownFor)
                guard let self, self.work[alias]?.done == at else { return }
                self.work[alias] = nil
            }
        } else if now().timeIntervalSince(running.since) > Self.workingFor {
            work[box.alias] = nil
        }
    }

    private func linked() -> [Box] {
        var boxes: [Box] = []
        for (alias, fresh) in links {
            if let box = fresh() { boxes.append(box) } else { links[alias] = nil }
        }
        return boxes
    }

    private func considerAll() {
        for box in linked() { consider(box) }
    }

    /// One release file to `to`.
    @Sendable nonisolated static func fetch(_ url: URL, _ to: URL) async throws {
        let (file, response) = try await URLSession.shared.download(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            try? FileManager.default.removeItem(at: file)
            throw ReleaseError.missing(url.lastPathComponent)
        }
        try FileManager.default.moveItem(at: file, to: to)
    }

    /// This Mac's name as people know it.
    nonisolated package static func computerName() -> String {
        #if os(macOS)
        Host.current().localizedName ?? ProcessInfo.processInfo.hostName
        #else
        ProcessInfo.processInfo.hostName
        #endif
    }
}

extension BoxUpdates.Box {
    /// A linked box as its connection knows it; nil before its welcome.
    @MainActor
    package init?(_ connection: HostConnection) {
        guard let version = connection.hostVersion else { return nil }
        self.init(
            alias: connection.alias, version: version, caps: connection.caps,
            working: connection.chats.values.contains { $0.running || $0.state == .working },
            send: { [weak connection] in connection?.post($0) ?? false },
            fresh: { [weak connection] in connection.flatMap { BoxUpdates.Box($0) } })
    }
}
