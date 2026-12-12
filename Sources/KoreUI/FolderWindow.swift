import SwiftUI

struct FolderWindow: View {
    let folder: URL
    var moved: (URL) -> Void = { _ in }
    @StateObject private var workspace: Local<Workspace>
    @StateObject private var fullScreen = Local(false)
    @StateObject private var historyOpen = Local(false)
    @StateObject private var clockSpot = Held(CGRect.zero)
    @StateObject private var clockFrame = Local(CGRect.zero)
    @StateObject private var heldContent = Local<CGFloat?>(nil)

    init(folder: URL, moved: @escaping (URL) -> Void = { _ in }) {
        self.folder = folder
        self.moved = moved
        _workspace = StateObject(wrappedValue: Local(Workspace.forWindow(folder, restore: !DevSnapshot.singleTab)))
    }

    init(box: BoxBinding) {
        folder = box.folderURL
        _workspace = StateObject(wrappedValue: Local(Workspace.forBox(box)))
    }

    var body: some View {
        GeometryReader { geometry in
            let workspace = workspace.value
            let floating = geometry.size.width < Layout.Explorer.overlayBelow
            let docked = workspace.explorerOpen && !floating
            let devicesDocked = workspace.devicesOpen && !floating
            let content = geometry.size.width - (docked ? workspace.explorerWidth + Stroke.hairline : 0)
                - (devicesDocked ? workspace.devicesWidth + Stroke.hairline : 0)
            let held = heldContent.value
            let column = ChatColumn.fitting(held ?? content)
            VStack(spacing: 0) {
                TitleRow(onFullScreenChange: { fullScreen.value = $0 }) {
                    TabBar(
                        workspace: workspace,
                        height: Zoom.titleRow(bar: fullScreen.value ? 40 : max(geometry.safeAreaInsets.top, 28), scale: Zoom.shared.scale),
                        leadingInset: fullScreen.value ? 10 : 82,
                        explorerDock: docked ? workspace.explorerWidth : devicesDocked ? workspace.devicesWidth : nil,
                        historyOpen: $historyOpen.value,
                        clockFrame: Binding(get: { clockSpot.value }, set: { spot in
                            clockSpot.value = spot
                            if historyOpen.value { clockFrame.value = spot }
                        })
                    )
                }
                .zIndex(1)
                HStack(spacing: 0) {
                    if docked, let box = workspace.box {
                        BoxExplorer(workspace: workspace, box: box, floating: false).frame(width: workspace.explorerWidth)
                            .boxGitShown(box, in: workspace)
                        ExplorerSash(width: Binding(get: { workspace.explorerWidth }, set: { workspace.explorerWidth = $0 })) { held in
                            heldContent.value = held ? content : nil
                            workspace.paneDragging = held
                        }
                    } else if docked, let store = workspace.files {
                        ExplorerSidebar(workspace: workspace, store: store, floating: false)
                            .frame(width: workspace.explorerWidth)
                            .zIndex(heldContent.value == nil ? 0 : 1)
                        ExplorerSash(width: Binding(get: { workspace.explorerWidth }, set: { workspace.explorerWidth = $0 })) { held in
                            heldContent.value = held ? content : nil
                            workspace.paneDragging = held
                        }
                    } else if devicesDocked {
                        DevicesSidebar(holdKey: DevicesSidebar.key(workspace), floating: false)
                            .frame(width: workspace.devicesWidth)
                            .zIndex(heldContent.value == nil ? 0 : 1)
                        DevicesSash(width: Binding(get: { workspace.devicesWidth }, set: { workspace.devicesWidth = $0 })) { dragging in
                            heldContent.value = dragging ? content : nil
                            workspace.paneDragging = dragging
                        }
                    }
                    TerminalWorkspace(workspace: workspace)
                        .overlay { if let box = workspace.box { BoxOfflineDialog(box: box) } }
                        .overlay { MoveSheetLayer(workspace: workspace) }
                        .overlay(alignment: .top) { ChatPasteLineView(workspace: workspace) }
                        .environment(\.chatColumn, column)
                        .animation(nil, value: column)
                        .heldBesideSash(held)
                        // A text field in an overlay that reaches into the title bar gets no typing; keep it below.
                        .overlay(alignment: .topTrailing) {
                            HistoryPanel(workspace: workspace, isOpen: historyOpen.value, anchor: clockSpot.value) {
                                historyOpen.value = false
                            }
                            .frame(width: min(380, max(geometry.size.width - 16, 200)))
                            .padding(.top, Space.sm)
                            .padding(.trailing, Space.md)
                            .padding(.bottom, Space.xl)
                        }
                }
                .overlay(alignment: .leading) {
                    if workspace.explorerOpen, floating, let box = workspace.box {
                        ZStack(alignment: .leading) {
                            OutsidePress { if workspace.explorerOpen { workspace.explorerOpen = false } }
                            BoxExplorer(workspace: workspace, box: box, floating: true)
                                .boxGitShown(box, in: workspace)
                                .frame(width: min(Layout.Explorer.width, geometry.size.width - Layout.Explorer.overlayMargin))
                                .clipShape(UnevenRoundedRectangle(bottomTrailingRadius: Radius.panel, topTrailingRadius: Radius.panel))
                                .overlay(
                                    UnevenRoundedRectangle(bottomTrailingRadius: Radius.panel, topTrailingRadius: Radius.panel)
                                        .strokeBorder(Theme.border, lineWidth: Stroke.hairline)
                                )
                                .shadow(color: Elevation.floating.color, radius: Elevation.floating.radius, y: Elevation.floating.y)  // lint:allow the one shadow (Elevation.floating)
                                .onExitCommand { workspace.explorerOpen = false }
                        }
                    } else if workspace.explorerOpen, floating, let store = workspace.files {
                        ZStack(alignment: .leading) {
                            OutsidePress { if workspace.explorerOpen { workspace.explorerOpen = false } }
                                .storyMark(StoryID.Explorer.outside)
                            ExplorerSidebar(workspace: workspace, store: store, floating: true)
                                .frame(width: min(Layout.Explorer.width, geometry.size.width - Layout.Explorer.overlayMargin))
                                .clipShape(UnevenRoundedRectangle(bottomTrailingRadius: Radius.panel, topTrailingRadius: Radius.panel))
                                .overlay(
                                    UnevenRoundedRectangle(bottomTrailingRadius: Radius.panel, topTrailingRadius: Radius.panel)
                                        .strokeBorder(Theme.border, lineWidth: Stroke.hairline)
                                )
                                .shadow(color: Elevation.floating.color, radius: Elevation.floating.radius, y: Elevation.floating.y)  // lint:allow the one shadow (Elevation.floating)
                                .onExitCommand { workspace.explorerOpen = false }
                        }
                    }
                }
                .overlay(alignment: .leading) {
                    if workspace.devicesOpen, floating {
                        ZStack(alignment: .leading) {
                            OutsidePress { if workspace.devicesOpen { workspace.devicesOpen = false } }
                            DevicesSidebar(holdKey: DevicesSidebar.key(workspace), floating: true)
                                .frame(width: min(Layout.Devices.width, geometry.size.width - Layout.Explorer.overlayMargin))
                                .clipShape(UnevenRoundedRectangle(bottomTrailingRadius: Radius.panel, topTrailingRadius: Radius.panel))
                                .overlay(
                                    UnevenRoundedRectangle(bottomTrailingRadius: Radius.panel, topTrailingRadius: Radius.panel)
                                        .strokeBorder(Theme.border, lineWidth: Stroke.hairline)
                                )
                                .shadow(color: Elevation.floating.color, radius: Elevation.floating.radius, y: Elevation.floating.y)  // lint:allow the one shadow (Elevation.floating)
                                .onExitCommand { workspace.devicesOpen = false }
                        }
                    }
                }
                .overlay(alignment: .top) {
                    if let mode = workspace.quickOpen {
                        ZStack(alignment: .top) {
                            Color.clear.contentShape(Rectangle()).onTapGesture { workspace.quickOpen = nil }
                                .storyAction(StoryID.QuickOpen.outside) { workspace.quickOpen = nil }
                            QuickOpenView(
                                workspace: workspace, mode: mode, maxWidth: geometry.size.width - Size.QuickOpen.windowMargin
                            )
                            .id(mode)
                            .padding(.top, Space.md)
                        }
                    }
                }
                .onChange(of: floating, initial: true) { _, floats in workspace.explorerFloats = floats }
            }
            .ignoresSafeArea(.container, edges: .top)
            .animation(Motion.fade, value: historyOpen.value)
        }
        .background(PinchZoomHost(workspace: workspace.value, activeTab: workspace.value.activeID, openTabs: workspace.value.tabs.map(\.id)))
        .background(WindowReader { window in
            if let window {
                WindowColor.prepare(window)
                UnsavedGuard.install(on: window, for: workspace.value)
                workspace.value.window = window
            }
        })
        .frame(minWidth: Layout.Window.minWidth, minHeight: Layout.Window.minHeight)
        .navigationTitle(workspace.value.windowName)
        .focusedSceneValue(\.workspace, workspace.value)
        .modifier(TabKeys(workspace: workspace.value))
        .modifier(TerminalKeys(workspace: workspace.value))
        .onAppear {
            workspace.value.onFolderMoved = moved
            if let provider = DevSnapshot.startProvider {
                workspace.value.start(provider, in: workspace.value.activeTab)
                workspace.value.activeTab.chat?.launchModel = DevSnapshot.model
                if let mode = DevSnapshot.mode, let chat = workspace.value.activeTab.chat {
                    if chat.provider == .codex && mode == "plan" { chat.setPlanMode(true) } else { chat.setMode(mode) }
                }
                if let urls = DevSnapshot.attach { workspace.value.activeTab.chat?.attach(urls) }
                if let text = DevSnapshot.thenSend, let chat = workspace.value.activeTab.chat {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                        chat.draft = text
                        chat.send()
                    }
                }
                if let text = DevSnapshot.send, let chat = workspace.value.activeTab.chat {
                    chat.draft = text
                    chat.send()
                }
            }
            if DevSnapshot.openHistory { historyOpen.value = true }
            if DevSnapshot.explorer { workspace.value.explorerOpen = true }
            for file in DevSnapshot.files {
                workspace.value.openFile(file, preview: ProcessInfo.processInfo.environment["KORE_PREVIEW"] == "1")
            }
            if let line = DevSnapshot.line, let file = workspace.value.activeFile {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { file.editor.goTo(line: line) }
            }
            if let count = DevSnapshot.tabSwitches { DevSnapshot.switchTabs(count, in: workspace.value) }
            if let query = DevSnapshot.search {
                workspace.value.showSearch()
                workspace.value.searchStore().text = query
            }
            if let mode = DevSnapshot.quickOpen { workspace.value.quickOpen = mode == "line" ? .line : .files }
            for session in DevSnapshot.resumes {
                workspace.value.open(session)
                workspace.value.activeTab.chat?.launchModel = DevSnapshot.model
                if let text = DevSnapshot.send, let chat = workspace.value.activeTab.chat {
                    let after = Double(ProcessInfo.processInfo.environment["KORE_SEND_AFTER"] ?? "") ?? 0
                    DispatchQueue.main.asyncAfter(deadline: .now() + after) {
                        chat.draft = text
                        chat.send()
                    }
                }
            }
            if let first = DevSnapshot.resumes.first.flatMap({ session in workspace.value.tabs.first { $0.chat?.sessionId == session.id } }) {
                workspace.value.select(first)
            }
            DevBench.startIfRequested(workspace.value)
            DevSnapshot.captureIfRequested()
            DevSnapshot.dumpIfRequested { workspace.value.activeTab.chat }
            if let chat = workspace.value.activeTab.chat { DevSnapshot.drive(chat) }
        }
        .task { if !DevSnapshot.singleTab { await workspace.value.refresh() } }
        .onChange(of: workspace.value.saved) { workspace.value.save() }
    // SwiftUI may rebuild this view while the window stays, so chats must end with the window, not the view.
    }
}

private struct TitleRow<Content: View>: View {
    let onFullScreenChange: (Bool) -> Void
    @ViewBuilder let content: Content
    @StateObject private var reveal = Local(CGFloat(0))

    var body: some View {
        content
            .offset(y: reveal.value)
            .background(TitleBar(onFullScreenChange: onFullScreenChange) { reveal.value = $0 })
    }
}

struct FocusedWorkspaceKey: FocusedValueKey { typealias Value = Workspace }

extension FocusedValues {
    var workspace: Workspace? {
        get { self[FocusedWorkspaceKey.self] }
        set { self[FocusedWorkspaceKey.self] = newValue }
    }
}

private struct OutsidePress: View {
    let close: () -> Void

    var body: some View {
        Color.clear.contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { _ in close() })
    }
}

extension StoryID.Explorer {
    package static let outside = StoryID(.explorer, "outside")
}

extension StoryID.QuickOpen {
    package static let outside = StoryID(.quickopen, "outside")
}
