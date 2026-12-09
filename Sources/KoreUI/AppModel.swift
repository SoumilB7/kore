import AppKit
import HostClient
import KoreCore
import KoreModel
import Observation
import src
import SwiftUI

/// App-wide state: recent folders and whether the CLI is usable. Each window owns one
/// folder; there is no multi-folder workspace.
@MainActor @Observable
package final class AppModel {
    /// The app's one model, for a storyline host to open folders through (phase 12).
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
    /// Set when `claude` can't be run; nil when all is well.
    private(set) var cliProblem: String?
    /// Each CLI's login, app-wide.
    var accounts: AccountStore { .shared }

    /// SwiftUI's window actions, from the first window that appeared. Folders opened from
    /// outside before then wait in `pendingFolders`.
    @ObservationIgnored private var windowActions: (OpenWindowAction, DismissWindowAction)?
    @ObservationIgnored private var pendingFolders: [URL] = []

    init() {
        let paths = UserDefaults.standard.stringArray(forKey: Self.recentsKey) ?? []
        recents = paths.map { URL(fileURLWithPath: $0) }.filter(Self.isDirectory)
        // Folder trust's first run: every folder Kore already had is trusted.
        Workspace.seedFolderTrust(recents: paths.map { URL(fileURLWithPath: $0) })
        Self.shared = self
        UILog.start()
        OptionsMenu.install()
        AttachPanel.install()
        accounts.watch()
        // Folders' last work, read off the main thread before a menu asks.
        _ = LastWork.shared
        NetLiveness.start()
        // A box that takes logins comes up: what it's owed goes, and one sign-in held on both is found.
        if !StoryHost.installed {
            HostConnection.loginsReady = { _ in
                LoginMoves.shared.settle()
                LoginMoves.shared.check()
            }
        }
    }

    /// Opens (or focuses) a folder's window, the way a folder from outside the app is.
    package func openFolder(_ folder: URL) { openFromOutside([folder]) }

    /// Opens (or focuses) a box folder's window, a chat of it in front.
    func openBox(_ place: BoxPlace, chat: String?) {
        guard let openWindow = windowActions?.0 else { return }
        // A storyline's app never comes to the front over the person's own apps.
        if !StoryHost.installed { NSApp.activate() }
        BoxBinding.open(place, chat: chat, openWindow: openWindow)
    }

    /// Opens a box folder's window as the Welcome's row does (storylines).
    package func storyOpenBox(alias: String, folder: String) {
        guard let openWindow = windowActions?.0 else { return }
        BoxBinding.open(BoxPlace(alias: alias, folder: folder), chat: nil, openWindow: openWindow)
    }

    /// The Welcome window, where a folder (or a recent one) opens its window: the Dock menu's
    /// New Window.
    func showWelcome() {
        if !StoryHost.installed { NSApp.activate() }
        windowActions?.0(id: KoreApp.welcomeID)
    }

    /// The Welcome window, as Window ▸ Welcome Window opens it (storylines).
    package func storyShowWelcome() { windowActions?.0(id: KoreApp.welcomeID) }

    /// The Dock menu's items, by title (storylines).
    package var storyDockMenu: [String] { AppDelegate.dockMenu(self).items.map(\.title) }

    /// Picks a Dock menu item by title, as a click on it would (storylines).
    package func storyPickDockItem(_ title: String) {
        let menu = AppDelegate.dockMenu(self)
        guard let index = menu.items.firstIndex(where: { $0.title == title }) else { return }
        menu.performActionForItem(at: index)
    }

    /// The recent folders, newest first (storylines).
    package var storyRecents: [URL] { recents }

    /// Remove from Recent: the row is forgotten; the folder itself is left as it is.
    func forgetRecent(_ folder: URL) {
        let next = Self.forgetting(folder, in: recents)
        guard next != recents else { return }
        recents = next
        UserDefaults.standard.set(recents.map(\.path), forKey: Self.recentsKey)
    }

    /// `recents` without `folder` (however its path is written).
    static func forgetting(_ folder: URL, in recents: [URL]) -> [URL] {
        let gone = folder.standardizedFileURL.path
        return recents.filter { $0.standardizedFileURL.path != gone }
    }

    /// Welcome's keys' monitor is in (storylines wait for it before a key).
    @ObservationIgnored package internal(set) var welcomeTakesKeys = false

    /// The open-folder panel (New Folder in it): Open, or another verb (Sync).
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

    /// Opens (or focuses) the folder's window and closes the welcome window.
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

    /// Folders the system hands the app (`kore <folder>`, Dock drops). Each opens its window,
    /// or focuses it when it's already open.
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

    /// Reads both CLIs' logins (the Welcome's lines), and starts watching them for changes
    /// made outside Kore.
    func checkCLI() async {
        accounts.watch()
        async let claude: Void = accounts.refresh(ProviderDescriptor.claude.id)
        async let codex: Void = accounts.refresh(ProviderDescriptor.codex.id)
        _ = await (claude, codex)
        // Claude Code can't be run: why.
        if case .unreadable(let reason) = accounts.status(ProviderDescriptor.claude.id) {
            cliProblem = reason ?? "Claude Code couldn't be run."
        } else {
            cliProblem = nil
        }
    }

    /// The Welcome's line for the CLIs that aren't signed in; nil when none.
    var signedOutLine: String? {
        AccountText.welcome(signedOut: Registry.all.filter { accounts.status($0.id) == .signedOut }.map(\.usage.product))
    }

    /// One URL per folder however it was reached (panel, recents, `kore`, a symlinked path),
    /// so its window value matches and the open window is focused instead of duplicated.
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
    /// Path with the home directory shown as ~.
    var abbreviatedPath: String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
    }
}
