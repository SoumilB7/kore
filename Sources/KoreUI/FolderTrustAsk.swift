import AppKit
import SwiftUI
import HostClient
import LinkProtocol
import KoreCore
import src

/// Folder trust in a window (`FolderTrust`; the owner, 2026-12-03: ask once per new folder). The
/// first time a folder opens in Kore, one card: "Trust “name”?", Trust or Restricted. A restricted
/// folder's window has one quiet line in its title row that asks again. Every folder Kore had
/// before trust counts as trusted (`seedFolderTrust`). A box's folders are decided here too, and
/// the box is told (`folder.trust`), so its own launches there keep to it. A box that keeps them
/// itself (0.3.14, `device-ids`, F40) is their one writer: this Mac shows its word and says only
/// the owner's own decision.
extension Workspace {
    /// The box keeps this window's folder's trust itself (F40): its link says so.
    private var boxDecidesTrust: Bool { box?.connection.caps.contains(LinkMessage.Client.deviceIds) == true }

    /// The box's word on this window's folder: nil while undecided, or before its state is in.
    private var boxTrust: FolderTrust.State?? {
        guard let box, boxDecidesTrust else { return nil }
        let id = BoxFolder.windowId(box.folder)
        guard let window = box.connection.windows.first(where: { $0.id == id }) else { return .some(nil) }
        return .some(window.trust.flatMap(FolderTrust.State.init(rawValue:)))
    }
}


extension Workspace {
    /// This window's folder as trust knows it: the Mac's path, or the box and its path there.
    private var trustPlace: (box: String, path: String)? { box.map { ($0.alias, $0.folder) } }

    /// What was decided for this window's folder; nil while it hasn't been.
    package var trustState: FolderTrust.State? {
        if let said = boxTrust { return said }
        if let place = trustPlace { return FolderTrust.shared.state(box: place.box, folder: place.path) }
        return FolderTrust.shared.state(folder)
    }

    /// Its folder's own settings stay off (restricted, or not decided yet).
    package var folderRestricted: Bool {
        if let said = boxTrust { return said != .trusted }
        if let place = trustPlace { return FolderTrust.shared.isRestricted(box: place.box, folder: place.path) }
        return FolderTrust.shared.isRestricted(folder)
    }

    /// Whether a window asks: Kore's own windows on real folders. A temporary folder (an agent's
    /// scratch), a dev run, a test and a storyline never do, and stay restricted; a storyline
    /// about trust says so (`StorylineSeams.asksFolderTrust`).
    static func asksTrust(_ folder: URL) -> Bool { StorylineSeams.asksFolderTrust ?? (!KoreLog.isTestProcess && persists(folder)) }

    /// The card, once, as the window first shows (`window`), when nothing was decided. `again`:
    /// the title row's line asked (a restricted folder).
    func askTrust(again: Bool = false) async {
        guard let window, again || (trustState == nil && Self.asksTrust(folder)) else { return }
        // A box that decides: asked only once its state is in (its word may be there already).
        if boxDecidesTrust, box?.connection.isOnline != true, !again { return }
        guard !trustAsking else { return }
        trustAsking = true
        defer { trustAsking = false }
        let name = folder.lastPathComponent
        let question = AskQuestion(
            title: "Trust “\(name)”?",
            detail: "Its own settings can run commands: Claude Code and Codex hooks and MCP servers, and Python environments as notebook kernels. Restricted keeps them off; chats still work.",
            choices: [AskChoice("Restricted", .cancel), AskChoice("Trust", .accent)],
            preferred: 1, key: "trust")
        let answer = await KoreAsk.shared.ask(question, in: window)
        decideTrust(answer.choice == 1 ? .trusted : .restricted)
    }

    /// Kept in Kore's record; a box is told. Chats take it at their next launch.
    func decideTrust(_ state: FolderTrust.State) {
        if let box, boxDecidesTrust {
            // The box's to keep: the owner's decision said, its word comes back with its state.
            let (connection, path) = (box.connection, box.folder)
            Task { await connection.setFolderTrust(path, trusted: state == .trusted) }
            UILog.event("folder-trust", ["state": state.rawValue, "box": box.alias])
            return
        }
        if let place = trustPlace {
            FolderTrust.shared.set(box: place.box, folder: place.path, state)
        } else {
            FolderTrust.shared.set(folder, state)
        }
        tellBoxTrust()
        UILog.event("folder-trust", ["state": state.rawValue, "box": trustPlace?.box])
    }

    /// The box keeps its copy of this folder's trust: sent as the window opens and when it changes
    /// (an undecided folder as restricted, as the Mac takes it).
    func tellBoxTrust() {
        guard let box else { return }
        // A box that keeps them itself is told only a decision (`decideTrust`), once, in one line.
        if boxDecidesTrust { return noteBoxTrust(box) }
        let (connection, path, trusted) = (box.connection, box.folder, !folderRestricted)
        Task { await connection.setFolderTrust(path, trusted: trusted) }
    }

    /// The first run with trust: every folder Kore already had (recent folders, and every folder it
    /// kept tabs for) is trusted, so the owner's own work is never asked about.
    static func seedFolderTrust(recents: [URL]) {
        guard FolderTrust.shared.isNew else { return }
        let defaults = UserDefaults.standard
        let prefix = "openTabs."
        var folders = recents
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(prefix) {
            folders.append(URL(fileURLWithPath: String(key.dropFirst(prefix.count))))
        }
        for path in (defaults.dictionary(forKey: "openTabs") ?? [:]).keys { folders.append(URL(fileURLWithPath: path)) }
        // Each box set up before trust: the folders it served then.
        for box in BoxList.shared.boxes {
            FolderTrust.shared.seed(box: box.alias, folders: (HostCache(alias: box.alias).state()?.folders ?? box.folders).map(\.path))
        }
        FolderTrust.shared.seed(folders)
    }
}

/// A restricted folder's one quiet line in the title row: "Restricted · Trust", which asks again.
struct TrustCue: View {
    let workspace: Workspace
    @StateObject private var hovered = Local(false)

    var body: some View {
        // Restricted by choice, or not decided in a window that asks (the card was closed).
        if workspace.trustState == .restricted || (workspace.trustState == nil && Workspace.asksTrust(workspace.folder)) {
            Button { Task { await workspace.askTrust(again: true) } } label: {
                HStack(spacing: Space.xs) {
                    Text("Restricted").foregroundStyle(Theme.tertiary)
                    Text("·").foregroundStyle(Theme.tertiary)
                    Text("Trust").foregroundStyle(hovered.value ? Theme.text : Theme.accent)
                }
                .font(Chrome.label)
                .lineLimit(1)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovered.value = $0 }
            .tip("This folder's own settings are off: Claude Code and Codex hooks and MCP servers, its Python environments")
            .storyID(StoryID.Titlebar.trust)
            .layoutPriority(-1)
        }
    }
}

extension StoryID.Titlebar {
    /// A restricted folder's "Restricted · Trust" line.
    package static let trust = StoryID(.titlebar, "trust")
}

extension Workspace {
    /// The owner's one line, once per box, when it first decides its folders' trust itself (F40):
    /// this Mac's own copy for it isn't what counts there any more.
    func noteBoxTrust(_ box: BoxBinding) {
        let key = "boxTrustOwned." + box.alias
        guard Self.persists(folder), !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)
        activeTab.chat?.note("\(NodeNames.name(box.alias)) decides its folders' trust now; Kore asks there when one's new.")
    }
}

