import HostClient
import KoreCore
import src
import SwiftUI

package struct KoreApp: App {
    static let welcomeID = "welcome"

    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    private var app: AppModel { delegate.app }

    package init() {
        // Needed when launched as a bare binary (`swift run Kore`); a no-op inside Kore.app.
        NSApplication.shared.setActivationPolicy(.regular)
        // The login shell's PATH takes a second or two; read it while the window opens.
        CLIExecutable.prepare()
        StayAwake.start()
        ResourceGuardApp.start()
        // No field here takes a password or a one-time code, yet AppKit's AutoFill heuristics run
        // whenever a text field takes focus (each tab switch focuses its chat's composer): they
        // walk the window's key-view loop, every selectable line of the transcript included, and
        // build a hidden AutoFill window.
        UserDefaults.standard.register(defaults: ["NSAutoFillHeuristicsEnabled": false])
        // Kore draws its own tabs: the system's window tabs would add a second set, and their
        // Window menu items take ⌃⇥ and ⌃⇧⇥.
        NSWindow.allowsAutomaticWindowTabbing = false
        DispatchQueue.main.async {
            DevSnapshot.watchHangs()
            DevGallery.showIfRequested()
        }
    }

    package var body: some Scene {
        Window("New Window", id: Self.welcomeID) {
            WelcomeView()
                .environment(app)
                .modifier(WindowActions(app: app))
                .containerBackground(Theme.background, for: .window)
                .preferredColorScheme(.dark)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .defaultPosition(.center)
        .commands {
            CommandGroup(after: .appInfo) { StayAwakeCommands() }
            // Kore keeps its settings in the / menu, with no Settings window: ⌘, opens Account there.
            CommandGroup(replacing: .appSettings) { AccountCommands() }
            CommandGroup(replacing: .newItem) { FileCommands(app: app) }
            // SwiftUI has no save slot outside document apps.
            CommandGroup(after: .newItem) { SaveCommands() }
            // The system's Close ⌘W; Close Tab and Close Window replace it.
            CommandGroup(replacing: .saveItem) {}
            // ⌘P is quick open.
            CommandGroup(replacing: .printItem) {}
            // ⌘Q takes two (`QuitGuard`).
            CommandGroup(replacing: .appTermination) {
                Button("Quit Kore") { QuitGuard.shared.menuItem() }.keyboardShortcut("q")
            }
            CommandGroup(before: .toolbar) {
                ExplorerCommands()
            }
            CommandMenu("Terminal") { TerminalCommands() }
            CommandGroup(after: .toolbar) {
                Button("Zoom In") { Zoom.shared.zoomIn() }.keyboardShortcut("=")
                Button("Zoom Out") { Zoom.shared.zoomOut() }.keyboardShortcut("-")
                Button("Actual Size") { Zoom.shared.reset() }.keyboardShortcut("0")
            }
        }

        // One window per folder. Opening a folder that already has a window focuses it.
        WindowGroup(for: URL.self) { $folder in
            if let folder {
                FolderWindow(folder: folder) { $folder.wrappedValue = $0 }
                    .modifier(WindowActions(app: app))
                    .containerBackground(Theme.background, for: .window)
                    .preferredColorScheme(.dark)
            }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: Layout.Window.defaultWidth, height: Layout.Window.defaultHeight)

        // A folder on a box (`ssh <alias> kore-host attach`): its chats run there.
        WindowGroup(for: BoxPlace.self) { $place in
            if let value = $place.wrappedValue {
                BoxWindow(place: Binding(get: { value }, set: { $place.wrappedValue = $0 }))
                    .modifier(WindowActions(app: app))
                    .containerBackground(Theme.background, for: .window)
                    .preferredColorScheme(.dark)
            }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: Layout.Window.defaultWidth, height: Layout.Window.defaultHeight)
    }
}

/// Receives folders opened from outside the app: the `kore` command (`open -a Kore <folder>`)
/// and folders dropped on the Dock icon. It owns the app model so both it and the scenes see
/// the same one.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let app = AppModel()

    override init() {
        super.init()
        // Before any window: it sees every window close.
        _ = KoreAsk.shared
    }

    /// Chats still working, then unsaved file edits, in any window, are asked about first.
    /// Asked in Kore's own card over the front window (`KoreAsk`), so the answer comes later:
    /// AppKit waits (`terminateLater`) and hears it by `reply(toApplicationShouldTerminate:)`.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let workspaces = Workspace.all.allObjects
        let working = workspaces.reduce(0) { $0 + $1.workingChats }
        let terminals = workspaces.reduce(0) { $0 + $1.terminals.workingCount }
        let transfers = FileCarries.shared.active
        for workspace in workspaces { workspace.flushAutoSaves() }
        let files = workspaces.flatMap(\.unsavedFiles)
        guard working > 0 || terminals > 0 || transfers > 0 || !files.isEmpty else {
            // What's working is noted as it is now, before the CLIs end with Kore (Resume next time).
            Workspace.ending = true
            workspaces.forEach { $0.persistNow() }
            return .terminateNow
        }
        guard !quitAsking else { return .terminateCancel }
        quitAsking = true
        Task { @MainActor in
            var quit = await Self.confirmQuit(working: working, terminals: terminals, transfers: transfers)
            if quit { quit = await UnsavedGuard.confirm({ workspaces.flatMap(\.unsavedFiles) }, saveAll: { workspaces.forEach { $0.saveAll() } }) }
            if quit {
                Workspace.ending = true
                workspaces.forEach { $0.persistNow() }
            }
            quitAsking = false
            sender.reply(toApplicationShouldTerminate: quit)
        }
        return .terminateLater
    }

    /// A quit's question is up: another ⌘Q doesn't ask twice.
    private var quitAsking = false

    /// Quitting ends every CLI, and with it what its chat is doing, and pauses file transfers
    /// (they go on at the next launch): asked once, Cancel the default.
    static func confirmQuit(working: Int, terminals: Int, transfers: Int) async -> Bool {
        guard working > 0 || terminals > 0 || transfers > 0 else { return true }
        let pausing = transfers == 1 ? "1 transfer will pause" : "\(transfers) transfers will pause"
        let title: String
        let detail: String
        if working == 0, terminals == 0 {
            title = pausing
            detail = "\(transfers == 1 ? "It goes" : "They go") on from where \(transfers == 1 ? "it" : "they") stopped when Kore opens again."
        } else {
            title = terminals > 0 ? "Work is running in Kore" : (working == 1 ? "1 chat is working" : "\(working) chats are working")
            detail = (terminals > 0
                ? "Quitting stops working chats and this Mac's terminal commands, and ends its shells (a box's run on there)."
                : "Quitting stops their turns, agents and background commands.")
                + (transfers > 0 ? " \(pausing) until Kore opens again." : "")
        }
        return await KoreAsk.confirm(title, detail: detail, yes: "Quit", danger: true, cancelFirst: true, key: "quit")
    }

    /// The CLIs end with Kore: one left running would go on acting in a session Kore resumes
    /// in a new process next launch.
    func applicationWillTerminate(_ notification: Notification) {
        LinkTaps.quit?()
        // Transfers stop where they are, their checkpoints kept: the next launch goes on.
        FileCarries.shared.quit()
        // A box's shells run on there, for the next Kore to attach to (T18); this Mac's end.
        for workspace in Workspace.all.allObjects { workspace.terminals.shutdown(immediately: true, leaving: true) }
        // Each linked box hears goodbye before Kore goes.
        HostConnection.quitAll()
        // Jupyter's server (notebooks) shuts its kernels down on SIGTERM.
        JupyterEngine.shared.terminate()
        ProcessChild.finishClosing()
        StdioProcess.closeAll()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        app.openFromOutside(urls)
    }

    /// Right-clicking Kore in the Dock: New Window, above the system's own items.
    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? { Self.dockMenu(app) }

    static func dockMenu(_ app: AppModel) -> NSMenu {
        let menu = NSMenu()
        menu.addItem(DockItem("New Window") { app.showWelcome() })
        return menu
    }

    /// The local link's doorbell (`z-docs/link-protocol.md` §1): one Apple Event handler, and the
    /// only thing the link does at launch. A ring is handed to `LinkTaps.doorbell`.
    func applicationWillFinishLaunching(_ notification: Notification) {
        NSAppleEventManager.shared().setEventHandler(
            self, andSelector: #selector(ring(_:reply:)), forEventClass: Self.linkClass, andEventID: Self.linkRing)
    }

    static let linkClass: AEEventClass = 0x4B6F_5265  // 'KoRe'
    static let linkRing: AEEventID = 0x7269_6E67  // 'ring'

    @objc private func ring(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        guard let doorbell = LinkTaps.doorbell else {
            reply.setParam(NSAppleEventDescriptor(int32: -1743), forKeyword: keyErrorNumber)
            reply.setParam(NSAppleEventDescriptor(string: "denied"), forKeyword: keyErrorString)
            return
        }
        doorbell(event, reply)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        assert(NSApp is KoreApplication, "KoreApplication.install() before KoreApp.main()")
        // Once the windows have their autosave names.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { Self.pruneStaleWindowFrames() }
        // Transfers a quit, a crash or a restart stopped go on from their checkpoints.
        FileCarries.shared.restore()
        // Synced folders that keep syncing run from now on, windows or not.
        ChatMirrorTabs.install()
        ChatReminders.install()
        // A Jupyter server a crash left (and its kernels' children): a file check, nothing when none.
        JupyterEngine.sweepAfterCrash()
        SyncPairList.shared.startKeeping()
    }

    /// SwiftUI saves each window's frame under a key naming the window's whole view type,
    /// including a code address that changes with every build, so the keys pile up (850 after
    /// a day of builds) and saving the frame, which it does on every step of a resize, slows
    /// to ~85 ms. Keys of build-specific names that no open window uses are dropped.
    static func pruneStaleWindowFrames() {
        let live = Set(NSApp.windows.map { "NSWindow Frame " + $0.frameAutosaveName })
        // One write for all of them, off the main thread: a key at a time rewrites the whole
        // preferences file each time (seconds for hundreds of keys).
        Task.detached(priority: .utility) {
            let app = kCFPreferencesCurrentApplication
            guard let keys = CFPreferencesCopyKeyList(app, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? [String] else { return }
            let stale = keys.filter { $0.hasPrefix("NSWindow Frame ") && $0.contains("(unknown context at $") && !live.contains($0) }
            guard !stale.isEmpty else { return }
            CFPreferencesSetMultiple(nil, stale as CFArray, app, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
            CFPreferencesAppSynchronize(app)
        }
    }
}

/// Hands the app model SwiftUI's window actions, which only views can read, so folders
/// opened from outside can open (or focus) their windows.
private struct WindowActions: ViewModifier {
    let app: AppModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow

    func body(content: Content) -> some View {
        content.overlay(alignment: .top) { QuitNotice() }
            // A link no view of Kore's takes itself (a diff's file, a file tab's changes) is
            // `SafeOpen`'s too, never SwiftUI's own (which hands any URL to the system). Under a
            // storyline host no link reaches the system, whatever view opens it.
            .transformEnvironment(\.openURL) { open in
                open = OpenURLAction { url in
                    if StoryHost.installed { StoryHost.open(url) } else { Workspace.followAnywhere(url) }
                    return .handled
                }
            }
            .allowsWindowActivationEvents(StoryHost.installed && StoryHost.firstClicks ? true : nil)
            .onAppear {
            app.setWindowActions(openWindow: openWindow, dismissWindow: dismissWindow)
            Updater.shared.windowOpened()
        }
    }
}

private struct FileCommands: View {
    let app: AppModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @FocusedValue(\.workspace) private var workspace

    var body: some View {
        Button("New Tab") { workspace?.perform(.newTab) }
            .keyboardShortcut("t")
            .disabled(workspace?.can(.newTab) != true)
        Button("New Board") { workspace?.perform(.newBoard) }
            .keyboardShortcut("b", modifiers: [.command, .shift])
            .disabled(workspace?.can(.newBoard) != true)

        // Safari's tab keys. A folder window takes them before the menu (`TabKeys`); the
        // Welcome window has no tabs, so Close Tab closes it.
        Button("Close Tab") {
            if let workspace { workspace.perform(.closeTab) } else { NSApp.keyWindow?.performClose(nil) }
        }
        .keyboardShortcut("w")
        Button("Reopen Closed Tab") {
            if let workspace, workspace.canReopenClosedTab { workspace.reopenClosedTab() }
            else { app.reopenClosedWindow() }
        }
        .keyboardShortcut("t", modifiers: [.command, .shift])
        .disabled(workspace?.canReopenClosedTab != true && !app.canReopenClosedWindow)
        Button("Close Window") { NSApp.keyWindow?.performClose(nil) }
            .keyboardShortcut("w", modifiers: [.command, .shift])
        // D2: a box's window closes here only; this closes it on the box too.
        if let box = workspace?.box {
            Button("Close on \(NodeNames.name(box.alias))") { Task { await box.closeOnBoxAsking() } }
        }
        Divider()
        Button("Show Next Tab") { workspace?.perform(.nextTab) }
            .keyboardShortcut(.tab, modifiers: .control)
            .disabled(workspace == nil)
        Button("Show Previous Tab") { workspace?.perform(.previousTab) }
            .keyboardShortcut(.tab, modifiers: [.control, .shift])
            .disabled(workspace == nil)
        Menu("Go to Tab") {
            ForEach(1..<9) { n in
                Button("Tab \(n)") { workspace?.selectNumber(n) }
                    .keyboardShortcut(KeyEquivalent(Character("\(n)")))
            }
            Button("Last Tab") { workspace?.selectNumber(9) }
                .keyboardShortcut("9")
        }
        .disabled(workspace == nil)

        // VS Code's keys for moving the active tab.
        Button("Move Tab Right") { workspace?.perform(.moveTabRight) }
            .keyboardShortcut(.pageDown, modifiers: [.control, .shift])
            .disabled(workspace?.can(.moveTabRight) != true)
        Button("Move Tab Left") { workspace?.perform(.moveTabLeft) }
            .keyboardShortcut(.pageUp, modifiers: [.control, .shift])
            .disabled(workspace?.can(.moveTabLeft) != true)

        Button("Open Folder…") {
            if let folder = app.chooseFolder() {
                app.open(folder, openWindow: openWindow, dismissWindow: dismissWindow)
            }
        }
        .keyboardShortcut("o")

        // ⇧⌘1 is the editor's Replace.
        Button("New Window") { openWindow(id: KoreApp.welcomeID) }
            .keyboardShortcut("1", modifiers: [.command, .option])
    }
}

/// Save and go-to for the focused window's file tabs (VS Code's keys).
private struct SaveCommands: View {
    @FocusedValue(\.workspace) private var workspace

    var body: some View {
        @Bindable var autoSave = FileAutoSave.shared
        Button("Save") { workspace?.perform(.save) }
            .keyboardShortcut("s")
            .disabled(workspace?.can(.save) != true)
        Button("Save All") { workspace?.perform(.saveAll) }
            .keyboardShortcut("s", modifiers: [.command, .option])
            .disabled(workspace?.can(.saveAll) != true)
        Toggle("Auto Save", isOn: $autoSave.isEnabled)
        Divider()
        Button("Go to File…") { workspace?.perform(.goToFile) }
            .keyboardShortcut("p")
            .disabled(workspace?.can(.goToFile) != true)
        Button("Go to Line…") { workspace?.perform(.goToLine) }
            .keyboardShortcut("g", modifiers: .control)
            .disabled(workspace?.can(.goToLine) != true)
    }
}

/// ⌘,: the active chat's Account popup, as the / menu's Account opens it. ⌥⌘K: its Arsenal.
private struct AccountCommands: View {
    @FocusedValue(\.workspace) private var workspace

    var body: some View {
        // A tab with no chat (the picker) or an agent's has no composer for it: nothing happens.
        Button("Account…") { workspace?.openAccount() }
        .keyboardShortcut(",")
        .disabled(workspace == nil)
        // KoreNet's devices: the front window's pane; the popup where there's no folder window.
        Button("Devices…") {
            if let workspace { workspace.devicesOpen.toggle() } else { DevicesPopup.showFromMenu() }
        }
        // Hard to hit by chance; the tab's right-click shows it.
        Button("Arsenal") { workspace?.toggleArsenal() }
        .keyboardShortcut("k", modifiers: [.command, .option])
        .disabled(workspace == nil)
    }
}

private struct ExplorerCommands: View {
    @FocusedValue(\.workspace) private var workspace

    var body: some View {
        Button(workspace?.showsExplorer == true ? "Hide Explorer" : "Show Explorer") { workspace?.perform(.toggleExplorer) }
            .keyboardShortcut("e", modifiers: [.command, .shift])
            .disabled(workspace?.can(.toggleExplorer) != true)
        Button("Search") { workspace?.perform(.search) }
            .keyboardShortcut("f", modifiers: [.command, .shift])
            .disabled(workspace?.can(.search) != true)
        Divider()
        Button("Reload Tab") { workspace?.perform(.reloadTab) }
            .keyboardShortcut("r")
            .disabled(workspace?.can(.reloadTab) != true)
        Button("Reload Window") { workspace?.perform(.reload) }
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .disabled(workspace?.can(.reload) != true)
        Button("Stop") { workspace?.perform(.stop) }
            .keyboardShortcut(".")
            .disabled(workspace?.can(.stop) != true)
        Divider()
    }
}

private struct TerminalCommands: View {
    @FocusedValue(\.workspace) private var workspace

    var body: some View {
        Button("Show / Hide Terminal") { workspace?.terminals.toggle() }
            .keyboardShortcut("`", modifiers: [.control])
            .disabled(workspace == nil)
        Button("Rename Terminal…") {
            if let panel = workspace?.terminals, let entry = panel.active { panel.startRename(entry) }
        }
        .disabled(workspace?.terminals.isOpen != true || workspace?.terminals.active == nil)
        Button("New Terminal") { workspace?.terminals.newShell() }
            .keyboardShortcut("`", modifiers: [.control, .shift])
            .disabled(workspace == nil)
    }
}

/// A Dock menu item that runs its closure.
private final class DockItem: NSMenuItem {
    private let run: () -> Void

    init(_ title: String, run: @escaping () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) { fatalError("init(coder:) is not used") }

    @objc private func fire() { run() }
}

/// Storylines: quitting's question as ⌘Q asks it, answered without quitting.
package enum QuitQuestion {
    package static func ask(working: Int, terminals: Int, transfers: Int) async -> Bool {
        await AppDelegate.confirmQuit(working: working, terminals: terminals, transfers: transfers)
    }
}
