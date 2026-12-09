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
        // Window: its own folder; Workspace and up: any this box serves.
        let roots = tier(hc) < .drive ? [hc.record.folder] : config.folders
        let shown = shownPath(given, in: hc.record.folder)
        if FetchRules.secret(shown) { return not("\((shown as NSString).lastPathComponent) looks like a secret") }
        if tier(hc) < .drive, !inside(shown, [hc.record.folder]), config.folders.contains(where: { LinkFiles.inside(shown, $0) }) {
            // In the Mac's words (`AgentChannel.fetchFile`).
            return Self.failed(
                .tier,
                "A file outside this chat's window's folder needs Arsenal's \(AgentTools.tierName("drive")) tier; this chat has \(AgentTools.tierName(tier(hc).rawValue)). "
                    + AgentTools.howLine)
        }
        switch landFile(given, from: hc.record.folder, roots: roots, into: hc.record.folder, outside: "\(shown) is outside \(Self.boxName)'s open folders") {
        case .failure(let failed): return not(failed.why)
        case .success(let file):
            _ = boxArsenal.fetches[hc.id, default: RateLimiter(limit: FetchRules.fetchesPerHour, per: 3600)].take()
            let line = "Fetched \(file.name) from \(Self.boxName) → \(FetchRules.inbox)/\(file.landed)"
            hc.chat?.note("↓ " + line)
            return Self.ok(AgentFetched(file: file.path, message: line + "."))
        }
    }

    /// `given` as a path: absolute, from the home (`~`), or in `folder`.
    private func shownPath(_ given: String, in folder: String) -> String {
        let home = HostPaths.home(sessionEnv).path
        let absolute = given.hasPrefix("/") ? given : given == "~" || given.hasPrefix("~/") ? home + given.dropFirst() : folder + "/" + given
        return FetchRules.normalized(absolute)
    }

    /// `path` inside one of `roots`, links followed.
    private func inside(_ path: String, _ roots: [String]) -> Bool {
        let real = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        return roots.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }.contains { LinkFiles.inside(real, $0) }
    }

    /// One file (`given`, in `folder` or absolute) of `roots`, by `FetchRules`, copied into the
    /// inbox of the chat folder `into`: its name, the name it landed under, and where; or why not
    /// (`outside`: one in none of `roots`).
    func landFile(_ given: String, from folder: String, roots: [String], into: String, outside: String) -> Result<(name: String, landed: String, path: String), NotLanded> {
        let shown = shownPath(given, in: folder)
        let name = (shown as NSString).lastPathComponent
        if FetchRules.secret(shown) { return .failure(NotLanded("\(name) looks like a secret")) }
        guard inside(shown, roots) else { return .failure(NotLanded(outside)) }
        let real = URL(fileURLWithPath: shown).resolvingSymlinksInPath().path
        if FetchRules.secret(real) { return .failure(NotLanded("\(name) looks like a secret")) }
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: real, isDirectory: &isFolder) else { return .failure(NotLanded("\(shown) isn't there")) }
        if isFolder.boolValue { return .failure(NotLanded("\(shown) is a folder: fetch takes one file")) }
        let bytes = ((try? FileManager.default.attributesOfItem(atPath: real))?[.size] as? NSNumber)?.int64Value ?? 0
        if bytes > FetchRules.cap { return .failure(NotLanded("\(name) is \(bytes / 1_048_576) MB: \(FetchRules.cap / 1_048_576) MB at most")) }
        let inbox = URL(fileURLWithPath: into).appendingPathComponent(FetchRules.inbox, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: inbox, withIntermediateDirectories: true)
            let taken = Set(((try? FileManager.default.contentsOfDirectory(atPath: inbox.path)) ?? []).map { $0.lowercased() })
            let landed = CopyNames.free(name, duplicate: false) { taken.contains($0.lowercased()) }
            let target = inbox.appendingPathComponent(landed)
            try FileManager.default.copyItem(at: URL(fileURLWithPath: real), to: target)
            return .success((name, landed, target.path))
        } catch {
            return .failure(NotLanded("the copy failed: \(error.localizedDescription)"))
        }
    }
}

extension HostDaemon {
    /// Why an older Mac's trust write is refused (F40).
    static var trustOwnedLine: String { "\(boxName) decides its folders' trust now: update Kore on this Mac to change it there." }
}

/// Why a file didn't land (`landFile`), in a refusal's words.
struct NotLanded: Error {
    let why: String
    init(_ why: String) { self.why = why }
}
