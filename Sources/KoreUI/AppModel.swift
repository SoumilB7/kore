import AppKit
import HostClient
import KoreCore
import KoreModel
import Observation
import src
import SwiftUI

@MainActor @Observable
package final class AppModel {
    package private(set) static weak var shared: AppModel?
    private static let recentsKey = "recentFolders"
    private static let recentsLimit = 20

    private struct ClosedWindow {
        var folder: URL
        var snapshot: Workspace.Saved
    }
    private var closedWindows: [ClosedWindow] = []
    var canReopenClosedWindow: Bool { windowActions != nil && !closedWindows.isEmpty }

    func rememberClosedWorkspace(folder: URL, snapshot: Workspace.Saved) {
        let folder = Self.canonical(folder)
        closedWindows.removeAll { $0.folder == folder }
        closedWindows.append(ClosedWindow(folder: folder, snapshot: snapshot))
        closedWindows = Array(closedWindows.suffix(20))
    }

    func reopenClosedWindow() {
        guard let (openWindow, dismissWindow) = windowActions else { return }
        while let closed = closedWindows.popLast() {
            guard Self.isDirectory(closed.folder) else { continue }
            Workspace.restoreOnNextOpen(folder: closed.folder, snapshot: closed.snapshot)
            open(closed.folder, openWindow: openWindow, dismissWindow: dismissWindow)
            return
        }
    }

    private(set) var recents: [URL] = []
    private(set) var cliProblem: String?
    var accounts: AccountStore { .shared }

    @ObservationIgnored private var windowActions: (OpenWindowAction, DismissWindowAction)?
    @ObservationIgnored private var pendingFolders: [URL] = []

    init() {
        let paths = UserDefaults.standard.stringArray(forKey: Self.recentsKey) ?? []
        recents = paths.map { URL(fileURLWithPath: $0) }.filter(Self.isDirectory)
        Workspace.seedFolderTrust(recents: paths.map { URL(fileURLWithPath: $0) })
        Self.shared = self
        UILog.start()
        OptionsMenu.install()
        AttachPanel.install()
        accounts.watch()
        _ = LastWork.shared
        NetLiveness.start()
        if !StoryHost.installed {
            HostConnection.loginsReady = { _ in
                LoginMoves.shared.settle()
                LoginMoves.shared.check()
            }
        }
    }

    package func openFolder(_ folder: URL) { openFromOutside([folder]) }

    func openBox(_ place: BoxPlace, chat: String?) {
        guard let openWindow = windowActions?.0 else { return }
        if !StoryHost.installed { NSApp.activate() }
        BoxBinding.open(place, chat: chat, openWindow: openWindow)
    }

    package func storyOpenBox(alias: String, folder: String) {
        guard let openWindow = windowActions?.0 else { return }
        BoxBinding.open(BoxPlace(alias: alias, folder: folder), chat: nil, openWindow: openWindow)
    }

    func showWelcome() {
        if !StoryHost.installed { NSApp.activate() }
        windowActions?.0(id: KoreApp.welcomeID)
    }

    package func storyShowWelcome() { windowActions?.0(id: KoreApp.welcomeID) }

    package var storyDockMenu: [String] { AppDelegate.dockMenu(self).items.map(\.title) }

    package func storyPickDockItem(_ title: String) {
        let menu = AppDelegate.dockMenu(self)
        guard let index = menu.items.firstIndex(where: { $0.title == title }) else { return }
        menu.performActionForItem(at: index)
    }

    package var storyRecents: [URL] { recents }

    func forgetRecent(_ folder: URL) {
        let next = Self.forgetting(folder, in: recents)
        guard next != recents else { return }
        recents = next
        UserDefaults.standard.set(recents.map(\.path), forKey: Self.recentsKey)
    }

    static func forgetting(_ folder: URL, in recents: [URL]) -> [URL] {
        let gone = folder.standardizedFileURL.path
        return recents.filter { $0.standardizedFileURL.path != gone }
    }

    @ObservationIgnored package internal(set) var welcomeTakesKeys = false

    func chooseFolder(prompt: String = "Open", message: String? = nil) -> URL? {
        if StoryHost.installed {
            StoryHost.picks.append(prompt)
            return StoryHost.pickedFolder
        }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = prompt
        if let message { panel.message = message }
        return panel.runModal() == .OK ? panel.url : nil
    }

    func open(_ folder: URL, openWindow: OpenWindowAction, dismissWindow: DismissWindowAction) {
        let folder = Self.canonical(folder)
        closedWindows.removeAll { $0.folder == folder }
        recents.removeAll { $0 == folder }
        recents.insert(folder, at: 0)
        recents = Array(recents.prefix(Self.recentsLimit))
        UserDefaults.standard.set(recents.map(\.path), forKey: Self.recentsKey)
        openWindow(value: folder)
        dismissWindow(id: KoreApp.welcomeID)
    }

    func openFromOutside(_ urls: [URL]) {
        let folders = urls.filter(Self.isDirectory)
        guard let (openWindow, dismissWindow) = windowActions else {
            pendingFolders += folders
            return
        }
        for folder in folders { open(folder, openWindow: openWindow, dismissWindow: dismissWindow) }
    }

    func setWindowActions(openWindow: OpenWindowAction, dismissWindow: DismissWindowAction) {
        windowActions = (openWindow, dismissWindow)
        let folders = pendingFolders
        pendingFolders = []
        for folder in folders { open(folder, openWindow: openWindow, dismissWindow: dismissWindow) }
    }

    func checkCLI() async {
        accounts.watch()
        async let claude: Void = accounts.refresh(ProviderDescriptor.claude.id)
        async let codex: Void = accounts.refresh(ProviderDescriptor.codex.id)
        _ = await (claude, codex)
        if case .unreadable(let reason) = accounts.status(ProviderDescriptor.claude.id) {
            cliProblem = reason ?? "Claude Code couldn't be run."
        } else {
            cliProblem = nil
        }
    }

    var signedOutLine: String? {
        AccountText.welcome(signedOut: Registry.all.filter { accounts.status($0.id) == .signedOut }.map(\.usage.product))
    }

    static func canonical(_ url: URL) -> URL {
        guard let resolved = realpath(url.path, nil) else { return url.standardizedFileURL }
        defer { free(resolved) }
        return URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
    }

    private static func isDirectory(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }
}

extension URL {
    var abbreviatedPath: String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
    }
}
