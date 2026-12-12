import AppKit
import SwiftUI
import HostClient
import LinkProtocol
import KoreCore
import src

extension Workspace {
    private var boxDecidesTrust: Bool { box?.connection.caps.contains(LinkMessage.Client.deviceIds) == true }

    private var boxTrust: FolderTrust.State?? {
        guard let box, boxDecidesTrust else { return nil }
        let id = BoxFolder.windowId(box.folder)
        guard let window = box.connection.windows.first(where: { $0.id == id }) else { return .some(nil) }
        return .some(window.trust.flatMap(FolderTrust.State.init(rawValue:)))
    }
}


extension Workspace {
    private var trustPlace: (box: String, path: String)? { box.map { ($0.alias, $0.folder) } }

    var trustState: FolderTrust.State? {
        if let said = boxTrust { return said }
        if let place = trustPlace { return FolderTrust.shared.state(box: place.box, folder: place.path) }
        return FolderTrust.shared.state(folder)
    }

    var folderRestricted: Bool {
        if let said = boxTrust { return said != .trusted }
        if let place = trustPlace { return FolderTrust.shared.isRestricted(box: place.box, folder: place.path) }
        return FolderTrust.shared.isRestricted(folder)
    }

    static func asksTrust(_ folder: URL) -> Bool { StorylineSeams.asksFolderTrust ?? (!KoreLog.isTestProcess && persists(folder)) }

    func askTrust(again: Bool = false) async {
        guard let window, again || (trustState == nil && Self.asksTrust(folder)) else { return }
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

    func decideTrust(_ state: FolderTrust.State) {
        if let box, boxDecidesTrust {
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

    func tellBoxTrust() {
        guard let box else { return }
        if boxDecidesTrust { return noteBoxTrust(box) }
        let (connection, path, trusted) = (box.connection, box.folder, !folderRestricted)
        Task { await connection.setFolderTrust(path, trusted: trusted) }
    }

    static func seedFolderTrust(recents: [URL]) {
        guard FolderTrust.shared.isNew else { return }
        let defaults = UserDefaults.standard
        let prefix = "openTabs."
        var folders = recents
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(prefix) {
            folders.append(URL(fileURLWithPath: String(key.dropFirst(prefix.count))))
        }
        for path in (defaults.dictionary(forKey: "openTabs") ?? [:]).keys { folders.append(URL(fileURLWithPath: path)) }
        for box in BoxList.shared.boxes {
            FolderTrust.shared.seed(box: box.alias, folders: (HostCache(alias: box.alias).state()?.folders ?? box.folders).map(\.path))
        }
        FolderTrust.shared.seed(folders)
    }
}

struct TrustCue: View {
    let workspace: Workspace
    @StateObject private var hovered = Local(false)

    var body: some View {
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
    package static let trust = StoryID(.titlebar, "trust")
}

extension Workspace {
    func noteBoxTrust(_ box: BoxBinding) {
        let key = "boxTrustOwned." + box.alias
        guard Self.persists(folder), !UserDefaults.standard.bool(forKey: key) else { return }
        UserDefaults.standard.set(true, forKey: key)
        activeTab.chat?.note("\(NodeNames.name(box.alias)) decides its folders' trust now; Kore asks there when one's new.")
    }
}
