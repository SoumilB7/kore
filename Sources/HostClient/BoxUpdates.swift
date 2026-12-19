import Foundation
import KoreCore
import LinkProtocol
import Observation

@MainActor @Observable
package final class BoxUpdates {
    package static let shared = BoxUpdates()
    static let keepKey = "keepBoxesUpdated"
    nonisolated package static let retryAfter: TimeInterval = 30 * 60
    nonisolated static let workingFor: TimeInterval = 10 * 60
    nonisolated package static let shownFor: Duration = .seconds(5)

    let defaults: UserDefaults
    package var latest: String? {
        didSet { if latest != oldValue { considerAll() } }
    }
    package private(set) var work: [String: Work] = [:]
    package private(set) var said: [String: UpdateWire.Result] = [:]
    @ObservationIgnored package var now: () -> Date = Date.init
    @ObservationIgnored package var sleep: @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    @ObservationIgnored package var macName: () -> String = { BoxUpdates.computerName() }
    @ObservationIgnored package var mine: () -> String? = { HostWire.appVersion }
    @ObservationIgnored var mineCommit: () -> String? = { BoxHostBuild.here.commit }
    @ObservationIgnored package var mineBinary: @Sendable (String) async throws -> (url: URL, temporary: Bool) = { platform in
        var request = BoxBinary.Request(platform: platform)
        request.mayBuild = false
        return try await BoxBinary.local(request)
    }
    @ObservationIgnored package var download: @Sendable (URL, URL) async throws -> Void = BoxUpdates.fetch
    @ObservationIgnored var releaseBase: (String) -> String = { version in
        ProcessInfo.processInfo.environment["KORE_RELEASE_URL"] ?? "https://github.com/SoumilB7/kore/releases/download/v\(version)"
    }
    @ObservationIgnored var releaseKey = KoreReleaseKey.base64
    @ObservationIgnored package var folder = KoreFolders.caches.appendingPathComponent("box-release", isDirectory: true)
    @ObservationIgnored private(set) var asked: [String: (version: String, at: Date)] = [:]
    @ObservationIgnored private var links: [String: @MainActor () -> Box?] = [:]
    @ObservationIgnored private(set) var serving: [String: (folder: URL, names: Set<String>)] = [:]
    @ObservationIgnored private(set) var pushes: [String: Pushing] = [:]

    struct Pushing {
        var alias: String
        var version: String
        var binary: @Sendable (String) async throws -> (url: URL, temporary: Bool)
        var file: (url: URL, temporary: Bool, sha256: String, size: Int)?
    }

    nonisolated static let platforms: Set<String> = ["linux-x86_64", "linux-aarch64", "macos-arm64", "macos-x86_64"]

    package init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    package struct Work: Equatable, Sendable {
        package var to: String
        package var since: Date
        package var done: Date?
    }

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

    package struct Box {
        package var alias: String
        package var version: String
        package var caps: [String]
        package var working: Bool
        package var send: @MainActor (Data) -> Bool
        package var fresh: (@MainActor () -> Box?)?
        var unsigned = false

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

    package func linkedUp(_ box: Box) {
        if let fresh = box.fresh { links[box.alias] = fresh }
        settle(box)
        guard box.caps.contains(UpdateWire.cap) else { return }
        _ = box.send(StreamWire.encode(UpdateWire.Keep(on: keep, by: macName())))
        consider(box)
    }

    func consider(_ box: Box) {
        guard let version = due(box) else {
            if let version = pushDue(box) { _ = push(box, version: version, commit: mineCommit(), binary: mineBinary) }
            return
        }
        guard box.send(StreamWire.encode(UpdateWire.Update(id: "upd-\(UUID().uuidString.prefix(8))", version: version, by: macName()))) else { return }
        asked[box.alias] = (version, now())
        HostLog.note(box.alias, "update asked", "\(box.version) → \(version)")
    }

    package func due(_ box: Box) -> String? {
        guard keep, let latest, box.caps.contains(UpdateWire.cap), !box.working else { return nil }
        guard ReleaseManifest.newer(latest, than: box.version) || box.unsigned && latest == box.version else { return nil }
        if let running = work[box.alias], running.done == nil { return nil }
        if let last = asked[box.alias], last.version == latest, now().timeIntervalSince(last.at) < Self.retryAfter { return nil }
        return latest
    }

    func pushDue(_ box: Box) -> String? {
        guard keep, box.caps.contains(UpdateWire.pushCap), !box.working, let mine = mine(), ReleaseManifest.newer(mine, than: box.version) else { return nil }
        guard let latest, ReleaseManifest.newer(mine, than: latest) else { return nil }
        if let running = work[box.alias], running.done == nil { return nil }
        if let last = asked[box.alias], last.version == mine, now().timeIntervalSince(last.at) < Self.retryAfter { return nil }
        return mine
    }

    package enum Asked: Equatable, Sendable {
        case asked(String)
        case notReleased(mine: String?)
        case unsent
    }

    func askNow(_ box: Box, mine: String? = HostWire.appVersion) -> Asked {
        guard box.caps.contains(UpdateWire.cap), let latest, ReleaseManifest.newer(latest, than: box.version) else { return .notReleased(mine: mine) }
        if let fresh = box.fresh { links[box.alias] = fresh }
        said[box.alias] = nil
        guard box.send(StreamWire.encode(UpdateWire.Update(id: "upd-\(UUID().uuidString.prefix(8))", version: latest, by: macName()))) else { return .unsent }
        asked[box.alias] = (latest, now())
        work[box.alias] = Work(to: latest, since: now())
        HostLog.note(box.alias, "update asked", "\(box.version) → \(latest) (Update)")
        return .asked(latest)
    }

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

    func isPush(_ id: String) -> Bool { pushes[id] != nil }

    func pushPiece(_ get: UpdateWire.Get) async -> UpdateWire.Piece {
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

    private func endPushes(_ alias: String) {
        for (id, pushing) in pushes where pushing.alias == alias {
            if let file = pushing.file, file.temporary { try? FileManager.default.removeItem(at: file.url) }
            pushes[id] = nil
        }
    }

    package func answered(_ alias: String, _ result: UpdateWire.Result) {
        HostLog.note(alias, "update \(result.outcome.rawValue)", result.line)
        said[alias] = result
        switch result.outcome {
        case .started:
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

    func sendFiles(_ alias: String, version: String, asset: String) async {
        guard Self.isAsset(asset) else { return work[alias] = nil }
        let here = folder.appendingPathComponent(version, isDirectory: true)
        let names = ["SHA256SUMS", "SHA256SUMS.sig", asset]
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

    // Boxes are untrusted: only kore-host release asset names may be fetched at a box's request.
    static func isAsset(_ name: String) -> Bool {
        name.hasPrefix("kore-host-") && name.hasSuffix(".xz") && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) }
    }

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

    @Sendable nonisolated static func fetch(_ url: URL, _ to: URL) async throws {
        let (file, response) = try await URLSession.shared.download(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            try? FileManager.default.removeItem(at: file)
            throw ReleaseError.missing(url.lastPathComponent)
        }
        try FileManager.default.moveItem(at: file, to: to)
    }

    nonisolated static func computerName() -> String {
        #if os(macOS)
        Host.current().localizedName ?? ProcessInfo.processInfo.hostName
        #else
        ProcessInfo.processInfo.hostName
        #endif
    }
}

extension BoxUpdates.Box {
    static func working(_ chats: some Sequence<ChatMeta>) -> Bool {
        chats.contains { $0.running || $0.state == .working || $0.state == .needsYou || $0.background != nil || $0.queued > 0 }
    }

    @MainActor
    package init?(_ connection: HostConnection) {
        guard let version = connection.hostVersion else { return nil }
        self.init(
            alias: connection.alias, version: version, caps: connection.caps,
            working: Self.working(connection.chats.values),
            send: { [weak connection] in connection?.post($0) ?? false },
            fresh: { [weak connection] in connection.flatMap { BoxUpdates.Box($0) } })
        unsigned = connection.hostUnsigned != nil
    }
}
