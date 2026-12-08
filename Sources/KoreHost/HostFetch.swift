import AgentTools
import Foundation
import LinkProtocol

/// `file.fetch` of the box's own files, on the box (S2, F16): one file from a folder this box
/// serves into the asking chat's `.kore/inbox/`, by the Mac's rules (`FetchRules`). Window: its own
/// folder only; Workspace and up: any folder the box serves. A file on another device is the Mac's
/// (it needs Device there).
extension HostDaemon {
    /// Whether `given` names a file here: a plain path, or one on this box by its name.
    func fetchesHere(_ given: String?) -> Bool {
        guard let device = Self.fetchDevice(given) else { return true }
        return Self.namesThisBox(device)
    }

    /// The `device` of a `device:path`, or nil for a plain path.
    nonisolated static func fetchDevice(_ given: String?) -> String? {
        guard let given = given?.trimmingCharacters(in: .whitespaces), let colon = given.firstIndex(of: ":"),
            !given[..<colon].contains("/"), given.index(after: colon) < given.endIndex
        else { return nil }
        return String(given[..<colon])
    }

    static func namesThisBox(_ device: String) -> Bool {
        let name = device.lowercased()
        return name == boxName.lowercased() || name == ProcessInfo.processInfo.hostName.lowercased()
    }

    func fetch(_ hc: HostChat, _ args: AgentArgs) -> Data {
        func not(_ why: String) -> Data {
            let text = "Not fetched: \(why)"
            hc.chat?.note("⊘ " + text)
            return Self.failed(.refused, text)
        }
        guard var given = args.path?.trimmingCharacters(in: .whitespaces), !given.isEmpty, given.utf8.count <= 4096 else {
            return Self.failed(.invalid, "Name the file: device:path, or a path on this chat's device.")
        }
        if let free = boxArsenal.fetches[hc.id]?.nextFree() {
            return not("\(FetchRules.fetchesPerHour) fetches an hour at most: " + ArsenalRules.freesUp(free))
        }
        if let device = Self.fetchDevice(given) {
            // Another device's, with no Mac to fetch it from.
            guard Self.namesThisBox(device) else { return not("\(device) isn't \(Self.boxName), and Kore on the Mac isn't connected to fetch from it") }
            given = String(given.dropFirst(device.count + 1))
        }
        let home = HostPaths.home(sessionEnv).path
        let absolute =
            given.hasPrefix("/") ? given : given == "~" || given.hasPrefix("~/") ? home + given.dropFirst() : hc.record.folder + "/" + given
        let shown = FetchRules.normalized(absolute)
        let name = (shown as NSString).lastPathComponent
        if FetchRules.secret(shown) { return not("\(name) looks like a secret") }
        // Window: its own folder; Workspace and up: any this box serves. Links followed first.
        let roots = tier(hc) < .drive ? [hc.record.folder] : config.folders
        let real = URL(fileURLWithPath: shown).resolvingSymlinksInPath().path
        guard roots.map({ URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }).contains(where: { LinkFiles.inside(real, $0) }) else {
            if tier(hc) < .drive, config.folders.contains(where: { LinkFiles.inside(shown, $0) }) {
                // In the Mac's words (`AgentChannel.fetchFile`).
                return Self.failed(
                    .tier,
                    "A file outside this chat's window's folder needs Arsenal's \(AgentTools.tierName("drive")) tier; this chat has \(AgentTools.tierName(tier(hc).rawValue)). "
                        + AgentTools.howLine)
            }
            return not("\(shown) is outside \(Self.boxName)'s open folders")
        }
        if FetchRules.secret(real) { return not("\(name) looks like a secret") }
        var folder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: real, isDirectory: &folder) else { return not("\(shown) isn't there") }
        if folder.boolValue { return not("\(shown) is a folder: fetch takes one file") }
        let bytes = ((try? FileManager.default.attributesOfItem(atPath: real))?[.size] as? NSNumber)?.int64Value ?? 0
        if bytes > FetchRules.cap { return not("\(name) is \(bytes / 1_048_576) MB: \(FetchRules.cap / 1_048_576) MB at most") }
        let inbox = URL(fileURLWithPath: hc.record.folder).appendingPathComponent(FetchRules.inbox, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
            let taken = Set(((try? FileManager.default.contentsOfDirectory(atPath: inbox.path)) ?? []).map { $0.lowercased() })
            let landed = CopyNames.free(name, duplicate: false) { taken.contains($0.lowercased()) }
            let target = inbox.appendingPathComponent(landed)
            try FileManager.default.copyItem(at: URL(fileURLWithPath: real), to: target)
            _ = boxArsenal.fetches[hc.id, default: RateLimiter(limit: FetchRules.fetchesPerHour, per: 3600)].take()
            let line = "Fetched \(name) from \(Self.boxName) → \(FetchRules.inbox)/\(landed)"
            hc.chat?.note("↓ " + line)
            return Self.ok(AgentFetched(file: target.path, message: line + "."))
        } catch {
            return not("the copy failed: \(error.localizedDescription)")
        }
    }
}

extension HostDaemon {
    /// Why an older Mac's trust write is refused (F40).
    static var trustOwnedLine: String { "\(boxName) decides its folders' trust now: update Kore on this Mac to change it there." }
}
