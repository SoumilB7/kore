import HostClient
import KoreCore
import src
import SwiftUI

package struct KoreApp: App {
    static let welcomeID = "welcome"

    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    private var app: AppModel { delegate.app }

    package init() {
        NSApplication.shared.setActivationPolicy(.regular)
        CLIExecutable.prepare()
        StayAwake.start()
        ResourceGuardApp.start()
        // AppKit AutoFill heuristics walk the whole key-view loop and build a hidden window on every focus.
        UserDefaults.standard.register(defaults: ["NSAutoFillHeuristicsEnabled": false])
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
            CommandGroup(replacing: .appSettings) { AccountCommands() }
            CommandGroup(replacing: .newItem) { FileCommands(app: app) }
            CommandGroup(after: .newItem) { SaveCommands() }
            CommandGroup(replacing: .saveItem) {}
            CommandGroup(replacing: .printItem) {}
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

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let app = AppModel()

    override init() {
        super.init()
        _ = KoreAsk.shared
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let workspaces = Workspace.all.allObjects
        let working = workspaces.reduce(0) { $0 + $1.workingChats }
        let terminals = workspaces.reduce(0) { $0 + $1.terminals.workingCount }
        let transfers = FileCarries.shared.active
        for workspace in workspaces { workspace.flushAutoSaves() }
        let files = workspaces.flatMap(\.unsavedFiles)
        guard working > 0 || terminals > 0 || transfers > 0 || !files.isEmpty else {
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

    private var quitAsking = false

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

    // A CLI left running would keep acting in a session the next launch resumes in a new process.
    func applicationWillTerminate(_ notification: Notification) {
        LinkTaps.quit?()
        FileCarries.shared.quit()
        for workspace in Workspace.all.allObjects { workspace.terminals.shutdown(immediately: true, leaving: true) }
        HostConnection.quitAll()
        // Jupyter's server shuts its kernels down on SIGTERM.
        JupyterEngine.shared.terminate()
        ProcessChild.finishClosing()
        StdioProcess.closeAll()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        app.openFromOutside(urls)
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? { Self.dockMenu(app) }

    static func dockMenu(_ app: AppModel) -> NSMenu {
        let menu = NSMenu()
        menu.addItem(DockItem("New Window") { app.showWelcome() })
        return menu
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        NSAppleEventManager.shared().setEventHandler(
            self, andSelector: #selector(ring(_:reply:)), forEventClass: Self.linkClass, andEventID: Self.linkRing)
    }

    static let linkClass: AEEventClass = 0x4B6F_5265
    static let linkRing: AEEventID = 0x7269_6E67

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
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { Self.pruneStaleWindowFrames() }
        FileCarries.shared.restore()
        ChatMirrorTabs.install()
        ChatReminders.install()
        JupyterEngine.sweepAfterCrash()
        SyncPairList.shared.startKeeping()
        SyncPairList.shared.activeHere = { MacSides.keepsSynced(MacSides.shared.side($0.alias, $0.box)) }
        ChatMoves.recover()
        WindowFlipping.recover()
    }

    // SwiftUI's window frame keys include a per-build code address; stale keys pile up and slow every resize.
    static func pruneStaleWindowFrames() {
        let live = Set(NSApp.windows.map { "NSWindow Frame " + $0.frameAutosaveName })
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

private struct WindowActions: ViewModifier {
    let app: AppModel
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow

    func body(content: Content) -> some View {
        content.overlay(alignment: .top) { QuitNotice() }
            // SwiftUI's default openURL hands any URL to the system; links must go through SafeOpen.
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
            .disabled(workspace == nil)
        Button("New Board") { workspace?.perform(.newBoard) }
            .keyboardShortcut("b", modifiers: [.command, .shift])
            .disabled(workspace?.menu.newBoard != true)

        Button("Close Tab") {
            if let workspace { workspace.perform(.closeTab) } else { NSApp.keyWindow?.performClose(nil) }
        }
        .keyboardShortcut("w")
        Button("Reopen Closed Tab") {
            if let workspace, workspace.canReopenClosedTab { workspace.reopenClosedTab() }
            else { app.reopenClosedWindow() }
        }
        .keyboardShortcut("t", modifiers: [.command, .shift])
        .disabled(workspace?.menu.reopen != true && !app.canReopenClosedWindow)
        Button("Close Window") { NSApp.keyWindow?.performClose(nil) }
            .keyboardShortcut("w", modifiers: [.command, .shift])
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

        Button("Move Tab Right") { workspace?.perform(.moveTabRight) }
            .keyboardShortcut(.pageDown, modifiers: [.control, .shift])
            .disabled(workspace == nil)
        Button("Move Tab Left") { workspace?.perform(.moveTabLeft) }
            .keyboardShortcut(.pageUp, modifiers: [.control, .shift])
            .disabled(workspace == nil)

        Button("Open Folder…") {
            if let folder = app.chooseFolder() {
                app.open(folder, openWindow: openWindow, dismissWindow: dismissWindow)
            }
        }
        .keyboardShortcut("o")

        Button("New Window") { openWindow(id: KoreApp.welcomeID) }
            .keyboardShortcut("1", modifiers: [.command, .option])
    }
}

private struct SaveCommands: View {
    @FocusedValue(\.workspace) private var workspace

    var body: some View {
        @Bindable var autoSave = FileAutoSave.shared
        Button("Save") { workspace?.perform(.save) }
            .keyboardShortcut("s")
            .disabled(workspace?.menu.textFile != true)
        Button("Save All") { workspace?.perform(.saveAll) }
            .keyboardShortcut("s", modifiers: [.command, .option])
            .disabled(workspace?.menu.saveAll != true)
        Toggle("Auto Save", isOn: $autoSave.isEnabled)
        Divider()
        Button("Go to File…") { workspace?.perform(.goToFile) }
            .keyboardShortcut("p")
            .disabled(workspace?.menu.local != true)
        Button("Go to Line…") { workspace?.perform(.goToLine) }
            .keyboardShortcut("g", modifiers: .control)
            .disabled(workspace?.menu.textFile != true)
    }
}

private struct AccountCommands: View {
    @FocusedValue(\.workspace) private var workspace

    var body: some View {
        Button("Account…") { workspace?.openAccount() }
        .keyboardShortcut(",")
        .disabled(workspace == nil)
        Button("Devices…") {
            if let workspace { workspace.devicesOpen.toggle() } else { DevicesPopup.showFromMenu() }
        }
        Button("Arsenal") { workspace?.toggleArsenal() }
        .keyboardShortcut("k", modifiers: [.command, .option])
        .disabled(workspace == nil)
    }
}

private struct ExplorerCommands: View {
    @FocusedValue(\.workspace) private var workspace

    var body: some View {
        Button(workspace?.menu.showsExplorer == true ? "Hide Explorer" : "Show Explorer") { workspace?.perform(.toggleExplorer) }
            .keyboardShortcut("e", modifiers: [.command, .shift])
            .disabled(workspace?.menu.local != true)
        Button("Search") { workspace?.perform(.search) }
            .keyboardShortcut("f", modifiers: [.command, .shift])
            .disabled(workspace?.menu.local != true)
        Divider()
        Button("Reload Tab") { workspace?.perform(.reloadTab) }
            .keyboardShortcut("r")
            .disabled(workspace?.menu.local != true)
        Button("Reload Window") { workspace?.perform(.reload) }
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .disabled(workspace?.menu.local != true)
        Button("Stop") { workspace?.perform(.stop) }
            .keyboardShortcut(".")
            .disabled(workspace?.menu.stop != true)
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
        .disabled(workspace?.menu.terminalOpen != true || workspace?.menu.terminalActive != true)
        Button("New Terminal") { workspace?.terminals.newShell() }
            .keyboardShortcut("`", modifiers: [.control, .shift])
            .disabled(workspace == nil)
    }
}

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

package enum QuitQuestion {
    package static func ask(working: Int, terminals: Int, transfers: Int) async -> Bool {
        await AppDelegate.confirmQuit(working: working, terminals: terminals, transfers: transfers)
    }
}
