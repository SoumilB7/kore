import AppKit
import KoreCore
import SwiftUI
import UniformTypeIdentifiers

struct ExplorerButton: View {
    let workspace: Workspace
    let size: CGFloat
    @StateObject private var hovered = Local(false)

    var body: some View {
        let open = workspace.explorerOpen
        Button {
            workspace.explorerOpen.toggle()
        } label: {
            ExplorerGlyph()
                .fill(hovered.value || open ? Theme.text : Theme.secondary)
                .frame(width: Size.explorerGlyph, height: Size.explorerGlyph)
                .frame(width: size, height: size)
                .background(hovered.value || open ? Theme.surface : .clear, in: RoundedRectangle(cornerRadius: Radius.control))
                .overlay(alignment: .topTrailing) {
                    if workspace.hasUnsavedFiles {
                        Circle()
                            .fill(Theme.secondary)
                            .frame(width: Size.statusPoint, height: Size.statusPoint)
                            .padding(Size.avatarCutout)
                            .background(Theme.background, in: Circle())
                            .padding(Size.statusPointInset - Size.avatarCutout)
                    }
                }
                .contentShape(RoundedRectangle(cornerRadius: Radius.control))
        }
        .buttonStyle(.plain)
        .onHover { hovered.value = $0 }
        .tip(workspace.hint("Explorer", "⇧⌘E", .toggleExplorer))
    }
}

struct ExplorerSidebar: View {
    let workspace: Workspace
    let store: FilesStore
    let floating: Bool
    @FocusState private var focused: Bool
    @Environment(\.undoManager) private var undoManager
    @StateObject private var hovered = Local(false)
    @StateObject private var typed = Local("")
    @StateObject private var treeHeight = Local<CGFloat>(0)
    @StateObject private var typedAt = Held(Date.distantPast)
    @StateObject private var scrollTop = Held(Local(0))

    var body: some View {
        VStack(spacing: 0) {
            header
            content
            if workspace.sidebar != .search { TransferBar(root: .mac(store.root), window: workspace.folder.standardizedFileURL.path) }
        }
        .onChange(of: FileCarries.shared.revision) { store.carriesChanged() }
        .frame(maxHeight: .infinity, alignment: .top)
        .background(floating ? Theme.surface : Theme.background)
        .environment(\.listGround, floating ? .surface : .window)
        .onHover { hovered.value = $0 }
    }

    private var header: some View {
        let searching = workspace.sidebar == .search
        return HStack(spacing: Space.xs) {
            Text(searching ? "Search" : workspace.folder.lastPathComponent)
                .font(Chrome.bodyMedium)
                .foregroundStyle(Theme.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .tip(searching ? "Search in \(workspace.folder.lastPathComponent)" : workspace.folder.path)
                .contentShape(Rectangle())
                .onTapGesture { if !searching { store.pickOnly(nil) } }
                .storyID(StoryID.Explorer.title, press: { if !searching { store.pickOnly(nil) } })
            Spacer(minLength: Space.md)
            if searching {
                let search = workspace.searchStore()
                Group {
                    HeaderButton(symbol: "arrow.clockwise", help: "Refresh") { search.rerun() }
                    HeaderButton(symbol: "xmark.circle", help: "Clear") { search.clear() }
                    HeaderButton(
                        symbol: search.allCollapsed ? "rectangle.expand.vertical" : "rectangle.compress.vertical",
                        help: search.allCollapsed ? "Expand All" : "Collapse All"
                    ) { search.collapseOrExpandAll() }
                }
                .opacity(hovered.value ? 1 : 0)
            } else {
                Group {
                    HeaderButton(symbol: "doc.badge.plus", help: "New File") { store.startNew(folder: false) }
                        .storyID(StoryID.Explorer.newfile, press: { store.startNew(folder: false) })
                    HeaderButton(symbol: "folder.badge.plus", help: "New Folder") { store.startNew(folder: true) }
                        .storyID(StoryID.Explorer.newfolder, press: { store.startNew(folder: true) })
                    HeaderButton(symbol: "arrow.clockwise", help: "Refresh") { store.refresh() }
                        .storyID(StoryID.Explorer.refresh, press: { store.refresh() })
                    HeaderButton(symbol: "rectangle.compress.vertical", help: "Collapse all") { store.collapseAll() }
                        .storyID(StoryID.Explorer.collapse, press: { store.collapseAll() })
                }
                .opacity(hovered.value || focused ? 1 : 0)
            }
            HeaderButton(symbol: "magnifyingglass", isOn: searching, help: searching ? workspace.hint("Explorer", "⇧⌘E", .toggleExplorer) : workspace.hint("Search", "⇧⌘F", .search)) {
                if searching { workspace.sidebar = .explorer } else { workspace.showSearch() }
            }
            .storyID(searching ? StoryID.Explorer.filesTab : StoryID.Explorer.searchTab)
        }
        .padding(.horizontal, Layout.Explorer.headerInset)
        .frame(height: Layout.Explorer.header)
    }

    @ViewBuilder private var content: some View {
        if workspace.sidebar == .search {
            SearchView(workspace: workspace, store: workspace.searchStore())
        } else if !store.rootLoaded {
            DelayedSpinner().padding(.top, Layout.Explorer.stateTop)
        } else if workspace.folderLost {
            ExplorerState(message: "This folder was moved or deleted.", color: Theme.secondary, button: "Locate…") {
                workspace.locateFolder()
            }
        } else if store.rootError {
            ExplorerState(message: "Kore can't read this folder.", color: Theme.secondary, button: "Try Again") {
                workspace.followFolder()
                store.refresh()
            }
        } else if !store.hasRows {
            ExplorerState(message: "This folder is empty", color: Theme.tertiary, button: "New File") { store.startNew(folder: false) }
        } else {
            tree
        }
    }

    private var tree: some View {
        let touches = workspace.turnTouches
        return ScrollViewReader { proxy in
            ScrollView {
                TreeList(
                    store: store, workspace: workspace, touches: touches, focused: focused, typed: typed.value,
                    height: treeHeight.value, proxy: proxy, undo: undoManager, focus: { focused = true }
                )
                .equatable()
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { treeHeight.value = $0 }
            .onScrollGeometryChange(for: Int.self) { StickyFolderRows.top($0) } action: { _, top in scrollTop.value.value = top }
            .overlay(alignment: .top) {
                FilesSticky(store: store, top: scrollTop.value, floating: floating) { id in
                    StickyFolderRows.jump(to: id, rows: store.rows, height: treeHeight.value, proxy: proxy) {
                        focused = true
                        store.pointed = id
                        store.pickOnly(id)
                    }
                }
            }
            .focusable(interactions: .edit)
            .focused($focused)
            .focusEffectDisabled()
            .onChange(of: focused, initial: true) { _, now in if StoryHost.installed { store.storyHasKeys = now } }
            .onKeyPress(phases: .down) { press in key(press, rows: store.rows) }
            .onCommand(#selector(NSResponder.selectAll(_:))) { if store.edit == nil { store.pickAll() } }
            .onCommand(#selector(NSText.copy(_:))) { TreeActions.copy(store.chosenTops, cut: false, store: store) }
            .onCommand(#selector(NSText.cut(_:))) { TreeActions.copy(store.chosenTops, cut: true, store: store) }
            .onCommand(#selector(NSText.paste(_:))) {
                TreeActions.paste(into: store.targetFolder(), store: store, workspace: workspace, undo: undoManager)
            }
            .onAppear {
                store.undo = undoManager
                DevFileHooks.explorerShown(store: store, workspace: workspace, undo: undoManager)
            }
        }
    }

    private func key(_ press: KeyPress, rows: [FilesStore.Row]) -> KeyPress.Result {
        guard store.edit == nil else { return .ignored }
        let index = store.selection.flatMap { store.index(showing: $0) }
        func select(_ i: Int) {
            guard rows.indices.contains(i) else { return }
            store.pickOnly(rows[i].id)
        }
        func extend(_ i: Int) {
            guard rows.indices.contains(i) else { return }
            store.pickRange(to: rows[i].id)
        }
        switch press.key {
        case .downArrow where press.modifiers.contains(.shift): extend((index ?? -1) + 1)
        case .upArrow where press.modifiers.contains(.shift): extend((index ?? rows.count) - 1)
        case .downArrow where press.modifiers.contains(.command):
            if let index, !rows[index].isFolder { workspace.openFile(URL(fileURLWithPath: rows[index].id)) }
        case .downArrow: select((index ?? -1) + 1)
        case .upArrow: select((index ?? rows.count) - 1)
        case .rightArrow:
            guard let index, rows[index].isFolder else { return .handled }
            if let selection = store.selection, let next = rows[index].path(1, from: selection) {
                store.selection = next
            } else if rows[index].isOpen { select(index + 1) } else { store.expand(rows[index].id) }
        case .leftArrow:
            guard let index else { return .handled }
            let row = rows[index]
            if let selection = store.selection, let previous = row.path(-1, from: selection) {
                store.selection = previous
            } else if row.isFolder, row.isOpen {
                store.collapse(row.id)
            } else if let parent = rows[..<index].lastIndex(where: { $0.depth < row.depth }) {
                select(parent)
            }
        case .space:
            guard let index else { return .handled }
            let row = rows[index]
            if row.isFolder { store.toggle(row.id) } else { workspace.openFile(URL(fileURLWithPath: row.id), preview: true) }
        case .return:
            if index != nil, store.picked.isEmpty, let selection = store.selection { store.edit = .rename(selection) }
        // Cmd-Backspace sends U+007F, which SwiftUI's .delete (U+0008) doesn't match.
        case _ where (press.key == .delete || press.key.character == "\u{7F}") && press.modifiers.contains(.command):
            if index != nil { TreeActions.trash(store.chosenTops, store: store, undo: undoManager) }
        case .escape where !typed.value.isEmpty:
            typed.value = ""
        case .escape:
            if !store.stepBack() { return .ignored }
        default:
            return find(press, rows: rows, from: index) ? .handled : .ignored
        }
        return .handled
    }

    private func find(_ press: KeyPress, rows: [FilesStore.Row], from index: Int?) -> Bool {
        guard press.modifiers.isDisjoint(with: [.command, .control, .option]), !press.characters.isEmpty,
            press.characters.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) })
        else { return false }
        let now = Date()
        let fresh = now.timeIntervalSince(typedAt.value) > 1
        typedAt.value = now
        let query = (fresh ? "" : typed.value) + press.characters
        let start = fresh || query.count == 1 ? (index ?? -1) + 1 : (index ?? 0)
        let order = Array(rows[start...]) + Array(rows[..<min(start, rows.count)])
        guard let match = order.first(where: { $0.kind == .node && $0.names.last?.lowercased().hasPrefix(query.lowercased()) == true })
        else {
            typed.value = query
            return true
        }
        typed.value = query
        store.selection = match.id
        return true
    }
}

struct HeaderButton: View {
    let symbol: String
    var isOn = false
    var tint: Color?
    let help: String
    let action: () -> Void
    @StateObject private var hovered = Local(false)

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(Chrome.label)
                .foregroundStyle(isOn ? tint ?? Theme.text : hovered.value ? Theme.text : Theme.secondary)
                .frame(width: Size.Tree.headerButton, height: Size.Tree.headerButton)
                .hoverFill(hovered.value || isOn, isOn ? Theme.surfaceHover : Theme.toolHover)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered.value = $0 }
        .tip(help)
        .accessibilityLabel(Text(help))
    }
}

struct DelayedSpinner: View {
    @StateObject private var shown = Local(false)

    var body: some View {
        ProgressView()
            .controlSize(.small)
            .frame(width: Size.spinner, height: Size.spinner)
            .opacity(shown.value ? 1 : 0)
            .task {
                try? await Task.sleep(for: .milliseconds(150))
                shown.value = true
            }
    }
}

struct ExplorerState: View {
    let message: String
    let color: Color
    let button: String
    let action: () -> Void

    var body: some View {
        VStack(spacing: Space.md) {
            Text(message).font(Chrome.label).foregroundStyle(color)
            Button(button, action: action).buttonStyle(SubtleButtonStyle()).storyID(StoryID.Explorer.state)
        }
        .frame(maxWidth: .infinity)
        .padding(.top, Layout.Explorer.stateTop)
    }
}

extension StoryID.Explorer {
    package static let state = StoryID(.explorer, "state")
    package static let below = StoryID(.explorer, "below")
    package static func transfer(_ title: String, row: Int = 0) -> StoryID { StoryID(.explorer, "transfer", key: row == 0 ? title : "\(title)#\(row)") }
    package static let transferDismiss = StoryID(.explorer, "transfer.dismiss")
    package static let transferBar = StoryID(.explorer, "transfer.bar")
    package static let transferSummary = StoryID(.explorer, "transfer.summary")
    package static func transferRow(_ index: Int) -> StoryID { StoryID(.explorer, "transfer.row", key: String(index)) }
}

private struct FilesSticky: View {
    let store: FilesStore
    @ObservedObject var top: Local<Int>
    let floating: Bool
    let jump: (String) -> Void

    var body: some View {
        let pinned = FilesStore.stickyFolders(rows: store.rows, top: top.value)
        StickyFolderRows(
            rows: pinned.map { StickyFolderRows.Item(id: $0.id, depth: $0.depth, title: $0.names.joined(separator: " / ")) },
            floating: floating, relative: store.relative, jump: jump)
    }
}

struct StickyFolderRows: View {
    struct Item: Identifiable, Equatable {
        let id: String
        let depth: Int
        let title: String
    }

    let rows: [Item]
    let floating: Bool
    let relative: (String) -> String
    let jump: (String) -> Void

    static func top(_ geometry: ScrollGeometry) -> Int {
        max(0, Int((geometry.contentOffset.y + geometry.contentInsets.top) / Size.Tree.row))
    }

    @MainActor static func jump<R: TreeRowShape>(
        to id: String, rows: [R], height: CGFloat, proxy: ScrollViewProxy, select: () -> Void
    ) {
        guard let row = rows.first(where: { $0.id == id }) else { return }
        select()
        let above = CGFloat(min(row.depth, FilesStore.stickyLimit)) * Size.Tree.row
        let y = height > Size.Tree.row ? min(above / (height - Size.Tree.row), 1) : 0
        var instant = Transaction()
        instant.disablesAnimations = true
        withTransaction(instant) { proxy.scrollTo(id, anchor: UnitPoint(x: 0, y: y)) }
    }

    var body: some View {
        if !rows.isEmpty {
            VStack(spacing: 0) {
                ForEach(rows) { row in
                    StickyFolderRow(row: row, jump: jump)
                        .storyID(StoryID.Explorer.sticky(relative(row.id)), press: { jump(row.id) })
                }
            }
            .background(floating ? Theme.surface : Theme.background)
            .overlay(alignment: .bottom) {
                Rectangle().fill(Theme.border).frame(height: Stroke.hairline).allowsHitTesting(false)
            }
        }
    }
}

private struct StickyFolderRow: View {
    let row: StickyFolderRows.Item
    let jump: (String) -> Void
    @StateObject private var hovered = Local(false)
    @Environment(\.listGround) private var ground

    var body: some View {
        HStack(spacing: 0) {
            Spacer().frame(width: Size.Tree.leading + CGFloat(row.depth) * Size.Tree.indent)
            Image(systemName: "chevron.right")
                .font(Chrome.glyphTreeChevron)
                .foregroundStyle(Theme.secondary)
                .rotationEffect(.degrees(90))
                .frame(width: Size.Tree.chevronBox, height: Size.Tree.chevronBox)
            FileIconView(name: "", color: Theme.secondary, isFolder: true)
            Spacer().frame(width: Size.Tree.iconGap)
            Text(row.title).font(Chrome.body).foregroundStyle(Theme.text).lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 0)
        }
        .padding(.trailing, Size.Tree.trailing)
        .frame(height: Size.Tree.row)
        .background(hovered.value ? Theme.Row.hoverQuiet(ground) : .clear, in: RoundedRectangle(cornerRadius: Radius.chip))
        .padding(.horizontal, Size.Tree.rowInset)
        .contentShape(Rectangle())
        .onHover { hovered.value = $0 }
        .onTapGesture { jump(row.id) }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { jump(row.id) }
    }
}

private struct TreeList: View, Equatable {
    let store: FilesStore
    let workspace: Workspace
    let touches: [String: Workspace.Touch]
    let focused: Bool
    let typed: String
    let height: CGFloat
    let proxy: ScrollViewProxy
    let undo: UndoManager?
    let focus: () -> Void

    nonisolated static func == (a: Self, b: Self) -> Bool {
        a.store === b.store && a.touches == b.touches && a.focused == b.focused && a.typed == b.typed && a.height == b.height
    }

    var body: some View {
        let rows = store.rows
        let selection = store.selection
        let edit = store.edit
        let active = activeGuide(rows)
        let touchedFolders = Workspace.folders(of: touches)
        let marked = store.markedFolder
        let target = store.dropTarget
        let dropSegment = target.flatMap { target in store.row(showing: target).flatMap { $0.id == target ? nil : target } }
        let drop = dropSegment == nil ? target : nil
        let carrying = !FileCarries.shared.pending.isEmpty
        VStack(spacing: 0) {
        LazyVStack(spacing: 0) {
            ForEach(rows) { row in
                let isSelected = store.isChosen(row)
                TreeRow(
                    row: row, store: store, workspace: workspace,
                    isSelected: isSelected,
                    editing: row.kind != .node || edit == .rename(row.id),
                    state: store.state(of: row.id),
                    focused: focused && isSelected,
                    activeGuide: active.flatMap { row.id.hasPrefix($0.path + "/") ? $0.depth : nil },
                    touch: row.isFolder ? nil : touches[row.id],
                    folderTouched: row.isFolder && touchedFolders.contains(row.id),
                    typed: selection == row.id ? typed : "",
                    marked: marked.flatMap { row.shows($0) ? $0 : nil },
                    drop: drop.map { row.id == $0 ? .target : row.id.hasPrefix($0 + "/") ? .inside : .none } ?? .none,
                    carrying: carrying ? FileCarries.shared.progress(of: .mac(row.id)) : nil,
                    dropSegment: dropSegment.flatMap { row.shows($0) ? $0 : nil },
                    outlined: focused && selection == nil && row.id == rows.first?.id,
                    focus: focus
                )
                .equatable()
                .id(row.id)
            }
        }
        .overlay(alignment: .topLeading) {
            if let badge = store.dropping.badge {
                let index = badge.row.flatMap { store.index(showing: $0) } ?? rows.count
                DropBadge(badge: badge).offset(y: CGFloat(index) * Size.Tree.row)
            }
        }
        .animation(Motion.fade, value: store.dropping.badge?.text)
        .koreRowsMenu("explorer") { [store, workspace, undo] point in
            let rows = store.rows
            let i = Int((point.local.y / Size.Tree.row).rounded(.down))
            guard point.local.y >= 0, rows.indices.contains(i) else { return nil }
            let row = rows[i]
            return {
                if !store.isChosen(row) { store.pickOnly(row.id) }
                return TreeMenu(path: row.id, isFolder: row.isFolder, store: store, workspace: workspace, undo: undo).items
            }
        }
        .padding(.bottom, Space.md)
        .onAppear {
            store.dropping.nudge = { [store] path in
                let rows = store.rows
                guard let i = store.index(showing: path) else { return }
                withAnimation(.linear(duration: 0.12)) {
                    if i + 1 < rows.count { proxy.scrollTo(rows[i + 1].id) }
                    if i > 0 { proxy.scrollTo(rows[i - 1].id) }
                }
            }
        }
        .onChange(of: selection) { _, selection in
            let pointed = store.pointed
            store.pointed = nil
            guard let selection, selection != pointed else { return }
            var instant = Transaction()
            instant.disablesAnimations = true
            withTransaction(instant) { proxy.scrollTo(store.row(showing: selection)?.id ?? selection) }
        }
        Button {
            focus()
            store.pickOnly(nil)
        } label: {
            Color.clear
                .frame(height: max(height - CGFloat(rows.count) * Size.Tree.row - Space.md, 0))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .focusable(false)
        .accessibilityHidden(true)
        .storyID(StoryID.Explorer.below)
        .onDrop(of: TreeDrop.types, delegate: TreeDrop(folder: store.root, store: store, workspace: workspace, undo: undo))
        }
    }

    private func activeGuide(_ rows: [FilesStore.Row]) -> (path: String, depth: Int)? {
        guard let selection = store.selection, let row = store.row(showing: selection) else { return nil }
        let parent = row.isFolder && row.isOpen ? row.id : store.parent(of: row.id)
        guard parent != store.root, let folder = store.row(showing: parent), folder.id == parent else { return nil }
        return (parent, folder.depth)
    }
}

struct TreeMetrics: Equatable {
    var inset: CGFloat = 0, leading: CGFloat = 0, indent: CGFloat = 0, chevronBox: CGFloat = 0
    @MainActor init() {
        inset = Size.Tree.rowInset
        leading = Size.Tree.leading
        indent = Size.Tree.indent
        chevronBox = Size.Tree.chevronBox
    }
}

struct TreeGuides: Shape {
    let depth: Int
    var except: Int?
    var only: Int?
    var tree: TreeMetrics

    func path(in rect: CGRect) -> Path {
        var path = Path()
        for level in 0..<depth where only.map({ $0 == level }) ?? (level != except) {
            let x = tree.inset + tree.leading + CGFloat(level) * tree.indent + tree.chevronBox / 2
            path.addRect(CGRect(x: x, y: 0, width: Stroke.hairline, height: rect.height))
        }
        return path
    }
}

private struct TreeRow: View, Equatable {
    let row: FilesStore.Row
    let store: FilesStore
    let workspace: Workspace
    let isSelected: Bool
    let editing: Bool
    let state: GitStatus.State?
    let focused: Bool
    let activeGuide: Int?
    let touch: Workspace.Touch?
    let folderTouched: Bool
    let typed: String
    let marked: String?
    let drop: DropFill
    let carrying: Double?
    let dropSegment: String?
    let outlined: Bool
    let focus: () -> Void
    @StateObject private var hovered = Local(false)
    @Environment(\.undoManager) private var undoManager
    @Environment(\.listGround) private var ground

    nonisolated static func == (a: Self, b: Self) -> Bool {
        guard a.row == b.row, a.isSelected == b.isSelected, a.editing == b.editing, a.state == b.state else { return false }
        guard a.focused == b.focused, a.activeGuide == b.activeGuide, a.touch == b.touch, a.folderTouched == b.folderTouched else {
            return false
        }
        return a.typed == b.typed && a.marked == b.marked && a.drop == b.drop && a.carrying == b.carrying && a.dropSegment == b.dropSegment
            && a.outlined == b.outlined
    }

    private var dropFolder: String { row.isFolder ? row.id : (row.id as NSString).deletingLastPathComponent }

    var body: some View {
        let tint = state.map(Theme.Git.color)
        HStack(spacing: 0) {
            Spacer().frame(width: Size.Tree.leading + CGFloat(row.depth) * Size.Tree.indent)
            chevron
            FileIconView(
                name: editing ? "" : row.names[0], color: tint ?? (isSelected ? Theme.text : Theme.secondary),
                isFolder: row.isFolder)
            Spacer().frame(width: Size.Tree.iconGap)
            if editing {
                InlineNameField(row: row, store: store, workspace: workspace)
            } else {
                name(state: state)
                Spacer(minLength: Space.md)
                trailing(state)
            }
        }
        .padding(.trailing, Size.Tree.trailing)
        .frame(height: Size.Tree.row)
        .opacity(carrying == nil ? 1 : 0.5)
        .overlay(alignment: .bottom) { if let carrying { CarryBar(fraction: carrying).padding(.horizontal, Space.sm) } }
        .background(fill, in: RoundedRectangle(cornerRadius: Radius.chip))
        .animation(Motion.fade, value: drop)
        .overlay {
            if outlined {
                RoundedRectangle(cornerRadius: Radius.chip).strokeBorder(Theme.accentLine, lineWidth: Stroke.hairline)
            }
        }
        .padding(.horizontal, Size.Tree.rowInset)
        .background(alignment: .leading) { guides }
        .contentShape(Rectangle())
        .onHover { hovered.value = $0 }
        .onTapGesture { click() }
        .accessibilityElement(children: editing ? .contain : .combine)
        .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { click(count: 1, flags: []) }
        .storyID(StoryID.Explorer.row(store.relative(row.id)), press: click)
        .storyAction(StoryID.Explorer.row(store.relative(row.id)).part(.hover)) { hovered.value = true }
        .onDrag {
            TreeDrag.paths = store.isChosen(row) && !store.picked.isEmpty ? store.chosenTops : [row.id]
            return NSItemProvider(object: URL(fileURLWithPath: row.id) as NSURL)
        }
        .onDrop(
            of: TreeDrop.types,
            delegate: TreeDrop(
                folder: dropFolder, store: store, workspace: workspace, undo: undoManager, row: row.id, isFolder: row.isFolder,
                click: { click(count: 1, flags: []) }))
    }

    private var fill: Color {
        switch drop {
        case .target: return Theme.Tree.dropTarget
        case .inside: return Theme.Tree.dropInside
        case .none: break
        }
        if isSelected { return focused ? Theme.Row.selectedFocused : Theme.Row.selected(ground) }
        return hovered.value ? Theme.Row.hoverQuiet(ground) : .clear
    }

    @ViewBuilder private var chevron: some View {
        Group {
            if row.isFolder {
                Image(systemName: "chevron.right")
                    .font(Chrome.glyphTreeChevron)
                    .foregroundStyle(Theme.secondary)
                    .rotationEffect(.degrees(row.isOpen ? 90 : 0))
                    .animation(Motion.fade, value: row.isOpen)
            } else {
                Color.clear
            }
        }
        .frame(width: Size.Tree.chevronBox, height: Size.Tree.chevronBox)
    }

    @ViewBuilder private func name(state: GitStatus.State?) -> some View {
        let tint = state.map(Theme.Git.color)
        if row.names.count == 1 {
            Text(segment(0, tint: tint, marked: marked == row.id)).font(Chrome.body).lineLimit(1).truncationMode(.tail)
        } else {
            let paths = row.paths
            HStack(spacing: 0) {
                ForEach(paths.indices, id: \.self) { i in
                    if i > 0 { Text(" / ").foregroundStyle(Theme.tertiary) }
                    let path = paths[i]
                    let text = Text(segment(i, tint: tint, marked: marked == path)).lineLimit(1).truncationMode(.tail)
                        .background(dropSegment == path ? Theme.Tree.dropTarget : .clear, in: RoundedRectangle(cornerRadius: Radius.chip))
                        .contentShape(Rectangle())
                        .pointerStyle(.link)
                        .popupAwareHelp(store.relative(path))
                    if i == paths.count - 1 {
                        text.storyID(StoryID.Explorer.segment(store.relative(path)), press: click)
                    } else {
                        text
                            .onTapGesture { pick(path) }
                            .onDrop(of: TreeDrop.types, delegate: TreeDrop(folder: path, store: store, workspace: workspace, undo: undoManager, row: path))
                            .koreContextMenu("explorer") { TreeMenu(path: path, isFolder: true, store: store, workspace: workspace, undo: undoManager).items }
                            .storyID(StoryID.Explorer.segment(store.relative(path)), press: { pick(path) })
                    }
                }
            }
            .font(Chrome.body)
        }
    }

    private func segment(_ i: Int, tint: Color?, marked: Bool) -> AttributedString {
        let name = row.names[i]
        var text: AttributedString
        if i == row.names.count - 1, !typed.isEmpty, name.lowercased().hasPrefix(typed.lowercased()) {
            var matched = AttributedString(String(name.prefix(typed.count)))
            matched.foregroundColor = tint ?? Theme.accent
            matched.font = Chrome.bodySemibold
            var rest = AttributedString(String(name.dropFirst(typed.count)))
            rest.foregroundColor = tint ?? Theme.text
            text = matched + rest
        } else {
            text = AttributedString(name)
            text.foregroundColor = tint ?? Theme.text
        }
        if marked { text.underlineStyle = Text.LineStyle(pattern: .solid, color: Theme.accent) }
        return text
    }

    @ViewBuilder private func trailing(_ state: GitStatus.State?) -> some View {
        if let touch {
            HStack(spacing: Space.xs) {
                if touch.writing { BlinkingDot(size: Size.Tree.point) }
                if let index = touch.agentIndex {
                    AgentAvatar(index: index, name: touch.agentName ?? "", place: .crumb)
                }
                ChangeCounts(added: touch.added, removed: touch.removed, font: Chrome.captionDigits)
            }
            .tip("Changed by \(touch.help)")
        } else if row.isFolder, folderTouched || (state != nil && state != .ignored) {
            Circle()
                .fill(state.map(Theme.Git.color) ?? Theme.Git.modified)
                .frame(width: Size.Tree.point, height: Size.Tree.point)
        } else if let state, state != .ignored {
            if row.isFolder {
                Circle()
                    .fill(Theme.Git.color(state))
                    .frame(width: Size.Tree.point, height: Size.Tree.point)
            } else if let letter = Theme.Git.letter(state) {
                Text(letter)
                    .font(Chrome.captionStrong)
                    .foregroundStyle(Theme.Git.color(state))
                    .frame(width: Size.Tree.letterBox)
            }
        }
    }

    @ViewBuilder private var guides: some View {
        if row.depth > 0 {
            ZStack {
                TreeGuides(depth: row.depth, except: activeGuide, tree: TreeMetrics()).fill(Theme.Tree.guide)
                if let activeGuide { TreeGuides(depth: row.depth, only: activeGuide, tree: TreeMetrics()).fill(Theme.Tree.guideActive) }
            }
            .allowsHitTesting(false)
        }
    }

    private func click() {
        click(count: NSApp.mouseClickCount, flags: NSApp.currentEvent?.modifierFlags.intersection(.deviceIndependentFlagsMask) ?? [])
    }

    private func pick(_ path: String) {
        guard !editing else { return }
        focus()
        store.pointed = path
        store.pickOnly(path)
    }

    private func click(count: Int, flags: NSEvent.ModifierFlags) {
        guard !editing else { return }
        focus()
        store.pointed = row.id
        if flags.contains(.command) { return store.pickToggle(row.id) }
        if flags.contains(.shift) { return store.pickRange(to: row.id) }
        store.pickOnly(row.id)
        if row.isFolder {
            store.toggle(row.id)
        } else if count >= 2 {
            workspace.openFile(URL(fileURLWithPath: row.id), preview: false)
            workspace.activeFile?.editor.focus()
        } else {
            workspace.openFile(URL(fileURLWithPath: row.id), preview: true)
        }
    }
}

private struct InlineNameField: View {
    let row: FilesStore.Row
    let store: FilesStore
    let workspace: Workspace
    @StateObject private var name = Local("")
    @StateObject private var done = Held(false)
    @FocusState private var focused: Bool

    private var renamed: String {
        if case .rename(let path) = store.edit { (path as NSString).lastPathComponent } else { "" }
    }
    @Environment(\.undoManager) private var undoManager

    private var folder: String {
        switch store.edit {
        case .newFile(let parent), .newFolder(let parent): parent
        case .rename(let path): store.parent(of: path)
        case nil: store.root
        }
    }

    private var failure: FilesStore.Failure? {
        guard !name.value.isEmpty else { return nil }
        if case .rename(let path) = store.edit {
            let target = folder + "/" + name.value
            return target.lowercased() == path.lowercased() ? nil : store.clash(name.value, in: folder)
        }
        return store.clash(name.value, in: folder)
    }

    var body: some View {
        TextField("", text: $name.value)
            .textFieldStyle(.plain)
            .storyID(StoryID.Explorer.namefield)
            .selectsName(renamed, focused: focused, stem: !row.isFolder)
            .font(Chrome.body)
            .foregroundStyle(Theme.text)
            .focused($focused)
            .padding(.horizontal, Space.xs)
            .frame(height: Size.Tree.row - Space.xs)
            .background(Theme.background, in: RoundedRectangle(cornerRadius: Radius.chip))
            .overlay(
                RoundedRectangle(cornerRadius: Radius.chip)
                    .strokeBorder(failure == nil ? Theme.accentLine : Theme.danger, lineWidth: Stroke.hairline)
            )
            .overlay(alignment: .topLeading) {
                if let failure {
                    Text(failure.message)
                        .font(Chrome.caption)
                        .foregroundStyle(Theme.text)
                        .padding(Inset.row)
                        .panel(.panel)
                        .fixedSize()
                        .offset(y: Size.Tree.row)
                }
            }
            .zIndex(1)
            .onAppear {
                if case .rename(let path) = store.edit { name.value = (path as NSString).lastPathComponent }
                focused = true
            }
            .onSubmit { commit() }
            .onExitCommand { cancel() }
            .onChange(of: focused) { _, now in if !now { commit() } }
    }

    private func cancel() {
        done.value = true
        store.edit = nil
    }

    private func commit() {
        guard !done.value, let edit = store.edit else { return }
        let value = name.value.trimmingCharacters(in: .whitespaces)
        if value.isEmpty {
            cancel()
            return
        }
        if failure != nil { return }
        done.value = true
        let result: Result<String, FilesStore.Failure>
        var newFile = false
        switch edit {
        case .newFile(let parent):
            result = store.create(value, folder: false, in: parent)
            newFile = true
        case .newFolder(let parent):
            result = store.create(value, folder: true, in: parent)
        case .rename(let path):
            result = store.rename(path, to: value)
            if case .success(let target) = result { workspace.renamed(path, to: target) }
        }
        store.edit = nil
        switch result {
        case .success(let path):
            recordUndo(edit, made: path)
            store.selection = path
            if newFile {
                workspace.openFile(URL(fileURLWithPath: path))
                workspace.activeFile?.showsRaw = true
                workspace.activeFile?.editor.focus()
            }
        case .failure(let failure):
            TreeActions.show(failure)
        }
    }

    private func recordUndo(_ edit: FilesStore.Edit, made path: String) {
        let (store, workspace, undo) = (store, workspace, undoManager)
        switch edit {
        case .rename(let old) where old != path:
            Self.recordRename(from: old, to: path, store: store, workspace: workspace, undo: undo)
        case .newFile, .newFolder:
            Self.recordNew(path, store: store, undo: undo)
        default:
            break
        }
    }

    private static func recordRename(from old: String, to new: String, store: FilesStore, workspace: Workspace, undo: UndoManager?) {
        let oldName = (old as NSString).lastPathComponent
        let newName = (new as NSString).lastPathComponent
        TreeActions.record("Rename", undo: undo, store: store, back: {
            switch store.rename(new, to: oldName) {
            case .success(let back): workspace.renamed(new, to: back); return nil
            case .failure(let failure): return failure
            }
        }) {
            switch store.rename(old, to: newName) {
            case .success(let again):
                workspace.renamed(old, to: again)
                recordRename(from: old, to: again, store: store, workspace: workspace, undo: undo)
                return nil
            case .failure(let failure): return failure
            }
        }
    }

    private static func recordNew(_ path: String, store: FilesStore, undo: UndoManager?) {
        var trashed: [FilesStore.Trashed] = []
        TreeActions.record("New", undo: undo, store: store, back: {
            let result = store.trash([path])
            trashed = result.done
            return result.failure
        }) {
            let failure = store.restore(trashed)
            recordNew(path, store: store, undo: undo)
            return failure
        }
    }
}

@MainActor private struct TreeMenu {
    let path: String
    let isFolder: Bool
    let store: FilesStore
    let workspace: Workspace
    let undo: UndoManager?

    var items: [OptionItem] {
        let chosen = store.chosenTops
        if chosen.count > 1 {
            return [
                OptionItem("Reveal in Finder") { StoryHost.reveal(chosen.map { URL(fileURLWithPath: $0) }) },
                OptionItem("Compress \(chosen.count) Items") { Task { if let failure = await store.compress(chosen) { TreeActions.show(failure) } } }, .rule,
                OptionItem("Cut") { TreeActions.copy(chosen, cut: true, store: store) },
                OptionItem("Copy") { TreeActions.copy(chosen, cut: false, store: store) },
                OptionItem("Duplicate") { TreeActions.duplicate(chosen, store: store, workspace: workspace, undo: undo) }, .rule,
                OptionItem("Copy Paths") { TreeActions.copy(chosen.joined(separator: "\n")) },
                OptionItem("Copy Relative Paths") { TreeActions.copy(chosen.map(store.relative).joined(separator: "\n")) }, .rule,
                OptionItem("Move \(chosen.count) Items to Trash", destructive: true) { TreeActions.trash(chosen, store: store, undo: undo) },
            ]
        }
        let folder = isFolder ? path : store.parent(of: path)
        var items: [OptionItem] = [
            OptionItem("New File…") { store.pickOnly(path); store.startNew(folder: false) },
            OptionItem("New Folder…") { store.pickOnly(path); store.startNew(folder: true) }, .rule,
        ]
        if isFolder { items = LastWork.shared.macRow(path, workspace: workspace) { [self] in self.items } + items }
        if !isFolder {
            items += [OptionItem("Open") { workspace.openFile(URL(fileURLWithPath: path)) },
                      OptionItem(SafeOpen.defaultAppTitle(URL(fileURLWithPath: path))) { SafeOpen.openWithDefaultApp(URL(fileURLWithPath: path), in: workspace.window) }]
        }
        items += [
            OptionItem("Reveal in Finder") { StoryHost.reveal([URL(fileURLWithPath: path)]) },
            OptionItem("Open in Terminal") { workspace.terminals.newShell(folder: URL(fileURLWithPath: folder)) },
        ]
        if isFolder {
            items.append(OptionItem("Find in Folder…") { TreeActions.find(in: path, store: store, workspace: workspace) })
            items.append(OptionItem("Info") { FolderInfo.show(.mac(path)) })
        }
        items += [
            OptionItem("Compress") { Task { if let failure = await store.compress([path]) { TreeActions.show(failure) } } }, .rule,
            OptionItem("Cut") { TreeActions.copy([path], cut: true, store: store) },
            OptionItem("Copy") { TreeActions.copy([path], cut: false, store: store) },
        ]
        if TreeActions.canPaste(store: store) {
            items.append(OptionItem("Paste") { TreeActions.paste(into: folder, store: store, workspace: workspace, undo: undo) })
        }
        items += [
            OptionItem("Duplicate") { TreeActions.duplicate([path], store: store, workspace: workspace, undo: undo) }, .rule,
            OptionItem("Copy Path") { TreeActions.copy(path) },
            OptionItem("Copy Relative Path") { TreeActions.copy(store.relative(path)) }, .rule,
            OptionItem("Rename…") { store.edit = .rename(path) },
            OptionItem("Move to Trash", destructive: true) { TreeActions.trash([path], store: store, undo: undo) },
        ]
        return items
    }
}

@MainActor enum TreeDrag {
    static var paths: [String] = []

    static func expand(_ urls: [URL]) -> [URL] {
        guard urls.count == 1, paths.count > 1, paths.map(realPath).contains(realPath(urls[0].path)) else { return urls }
        defer { paths = [] }
        return paths.map { URL(fileURLWithPath: $0) }
    }
}

@MainActor
enum TreeActions {
    static var board: NSPasteboard { DraftClipboard.pasteboard }

    static func copy(_ text: String) {
        board.clearContents()
        board.setString(text, forType: .string)
    }

    static func trash(_ paths: [String], store: FilesStore, undo: UndoManager?) {
        guard !paths.isEmpty else { return }
        let window = NSApp.keyWindow
        Task { @MainActor in
            guard await KoreAsk.confirm(trashQuestion(paths), detail: trashDetail(paths, from: "the Trash"),
                                        yes: "Move to Trash", danger: true, key: "trash", in: window) else { return }
            let result = store.trash(paths)
            if let failure = result.failure { show(failure) }
            recordTrash(result.done, store: store, undo: undo)
        }
    }

    static func trashQuestion(_ paths: [String]) -> String {
        paths.count == 1
            ? "Are you sure you want to delete “\((paths[0] as NSString).lastPathComponent)”?"
            : "Are you sure you want to delete the following \(paths.count) items?"
    }

    static func trashDetail(_ paths: [String], from place: String) -> String {
        (paths.count == 1 ? "" : paths.prefix(10).map { ($0 as NSString).lastPathComponent }.joined(separator: "\n") + "\n\n")
            + "You can restore \(paths.count == 1 ? "it" : "them") from \(place)."
    }

    private static func recordTrash(_ done: [FilesStore.Trashed], store: FilesStore, undo: UndoManager?) {
        guard !done.isEmpty else { return }
        record("Move to Trash", undo: undo, store: store, back: { store.restore(done) }) {
            let again = store.trash(done.map(\.path))
            recordTrash(again.done, store: store, undo: undo)
            return again.failure
        }
    }

    static func record(
        _ name: String, undo: UndoManager?, store: FilesStore,
        back: @escaping @MainActor () -> FilesStore.Failure?, forward: @escaping @MainActor () -> FilesStore.Failure?
    ) {
        guard let undo else { return }
        undo.registerUndo(withTarget: store) { store in
            MainActor.assumeIsolated {
                if let failure = back() { show(failure) }
                undo.registerUndo(withTarget: store) { _ in
                    MainActor.assumeIsolated { if let failure = forward() { show(failure) } }
                }
                undo.setActionName(name)
            }
        }
        undo.setActionName(name)
    }

    static func copy(_ paths: [String], cut: Bool, store: FilesStore) {
        guard !paths.isEmpty else { return }
        FileClipboard.shared.put(paths.map { .mac($0) }, cut: cut)
        store.clipboard = (paths, cut)
    }

    static func canPaste(store: FilesStore) -> Bool { FileClipboard.shared.canPaste }

    static func paste(into folder: String, store: FilesStore, workspace: Workspace, undo: UndoManager?) {
        guard let clip = FileClipboard.shared.current() else { return }
        let paths = clip.items.compactMap { if case .mac(let path) = $0 { path } else { nil } }
        guard paths.count == clip.items.count else {
            return FilePaste.carry(clip.items, into: .mac(folder), move: clip.cut) { outcome in
                if clip.cut, outcome.failure == nil { FileClipboard.shared.pasted() }
                await store.landed(outcome.landed.compactMap { if case .mac(let path) = $0 { path } else { nil } })
            }
        }
        guard !paths.isEmpty else { return }
        Task {
            let result = await store.transfer(paths, into: folder, copy: !clip.cut, collision: { _ in .keepBoth }, moved: workspace.renamed)
            if let failure = result.failure { show(failure) }
            if clip.cut, !result.done.isEmpty {
                store.clipboard = nil
                FileClipboard.shared.pasted()
            }
            registerUndo(result.done, store: store, workspace: workspace, undo: undo)
        }
    }

    static func duplicate(_ paths: [String], store: FilesStore, workspace: Workspace, undo: UndoManager?) {
        Task {
            var done: [FilesStore.Transfer] = []
            for path in paths {
                let result = await store.transfer(
                    [path], into: store.parent(of: path), copy: true, collision: { _ in .keepBoth }, moved: workspace.renamed)
                if let failure = result.failure { show(failure) }
                done += result.done
            }
            registerUndo(done, store: store, workspace: workspace, undo: undo)
        }
    }

    static func fromOutside(_ paths: [String], store: FilesStore) -> Bool {
        paths.contains { !$0.hasPrefix(store.root + "/") }
    }

    static func find(in folder: String, store: FilesStore, workspace: Workspace) {
        let search = workspace.searchStore()
        search.include = folder == store.root ? "" : "./" + store.relative(folder) + "/**"
        if !search.include.isEmpty { search.showsDetails = true }
        workspace.showSearch()
    }

    static func drop(
        _ sources: [String], into folder: String, copy: Bool, store: FilesStore, workspace: Workspace, undo: UndoManager?,
        answer: FilesStore.Collision? = nil
    ) {
        let sources = sources.filter { store.canDrop($0, into: folder, copy: copy) }
        guard !sources.isEmpty else { return }
        let folderName = folder == store.root ? (folder as NSString).lastPathComponent : store.relative(folder)
        let window = NSApp.keyWindow
        Task { @MainActor in
            if sources.count > 1, answer == nil {
                guard await KoreAsk.confirm("\(copy ? "Copy" : "Move") \(sources.count) items into “\(folderName)”?",
                                            yes: copy ? "Copy" : "Move", key: copy ? "copy" : "move", in: window) else { return }
            }
            await transfer(sources, into: folder, folderName: folderName, copy: copy, store: store, workspace: workspace, undo: undo,
                           answer: answer, window: window)
        }
    }

    private static func transfer(
        _ sources: [String], into folder: String, folderName: String, copy: Bool, store: FilesStore, workspace: Workspace,
        undo: UndoManager?, answer: FilesStore.Collision?, window: NSWindow?
    ) async {
        var always = answer
        let result = await store.transfer(sources, into: folder, copy: copy, collision: { name in
            if let always { return always }
            let asked = await KoreAsk.shared.ask(
                AskQuestion(
                    title: "“\(name)” already exists in “\(folderName)”.",
                    detail: "Replacing it moves the one that's there to the Trash.",
                    choices: [AskChoice("Cancel", .cancel), AskChoice("Keep Both"), AskChoice("Replace", .danger)],
                    preferred: 2, tick: sources.count > 1 ? "Apply to all" : nil, key: "collision"),
                in: window)
            let choice: FilesStore.Collision = switch asked.choice {
            case 2: .replace
            case 1: .keepBoth
            default: .cancel
            }
            if asked.ticked { always = choice }
            return choice
        }, moved: workspace.renamed)
        if let failure = result.failure { show(failure) }
        registerUndo(result.done, store: store, workspace: workspace, undo: undo)
    }

    private static func registerUndo(_ done: [FilesStore.Transfer], store: FilesStore, workspace: Workspace, undo: UndoManager?) {
        guard let undo, !done.isEmpty else { return }
        undo.registerUndo(withTarget: store) { store in
            MainActor.assumeIsolated {
                if let failure = store.undo(done, moved: workspace.renamed) { show(failure) }
                undo.registerUndo(withTarget: store) { store in
                    MainActor.assumeIsolated {
                        let again = store.redo(done, moved: workspace.renamed)
                        if let failure = again.failure { show(failure) }
                        registerUndo(again.done, store: store, workspace: workspace, undo: undo)
                    }
                }
            }
        }
        undo.setActionName(done.first?.copied == true ? "Copy" : "Move")
    }

    static func show(_ failure: FilesStore.Failure) {
        let window = NSApp.keyWindow
        Task { @MainActor in await KoreAsk.tell(failure.message, key: "files-failure", in: window) }
    }
}

struct ExplorerSash: View {
    @Binding var width: CGFloat
    let dragging: (Bool) -> Void

    var body: some View {
        PaneSash(width: $width, range: Layout.Explorer.minWidth...Layout.Explorer.maxWidth, dragging: dragging) { width = Layout.Explorer.width }
            .storyID(StoryID.Explorer.sash)
    }
}

enum DropFill: Equatable { case none, target, inside }

private struct TreeDrop: DropDelegate {
    static let types: [UTType] = [.fileURL, .plainText]
    let folder: String
    let store: FilesStore
    let workspace: Workspace
    let undo: UndoManager?
    var row: String?
    var isFolder = true
    var click: (@MainActor () -> Void)?

    private var fromHere: Bool { row != nil && TreeDrag.paths == [row] }

    private func act(_ sources: DragSources) -> DropAct {
        DropRules.act(sources, into: .mac(folder), flags: NSEvent.modifierFlags, writable: FileManager.default.isWritableFile(atPath: folder))
    }

    func validateDrop(info: DropInfo) -> Bool { info.hasItemsConforming(to: [.fileURL]) || BoxDrag.active }

    func dropEntered(info: DropInfo) { _ = update(info) }

    func dropExited(info: DropInfo) { store.dropping.out(row: row) }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        if fromHere { return DropProposal(operation: DropRules.proposal(.move)) }
        return DropProposal(operation: DropRules.proposal(update(info)))
    }

    private func update(_ info: DropInfo) -> DropAct {
        guard !fromHere else { return .move }
        let sources = DragSources.now()
        let act = act(sources)
        let shown = folder == store.root ? (folder as NSString).lastPathComponent : store.relative(folder)
        store.dropping.over(
            row: row, isFolder: isFolder, folder: folder, point: info.location, act: act,
            text: DropRules.badge(act, sources: sources, into: .mac(folder), shown: shown))
        return act
    }

    func performDrop(info: DropInfo) -> Bool {
        let act = fromHere ? DropAct.move : act(DragSources.now())
        store.dropping.ended(droppedInto: act == .refused ? nil : folder)
        guard act != .refused else { return false }
        let providers = info.itemProviders(for: [.fileURL])
        let (folder, store, workspace, undo, row, click) = (folder, store, workspace, undo, row, click)
        if providers.isEmpty {
            let texts = info.itemProviders(for: [.plainText])
            Task { @MainActor in
                guard let places = await BoxDrag.places(texts) else { return }
                FilePaste.carry(places, into: .mac(folder), move: act == .move) { outcome in
                    await store.landed(outcome.landed.compactMap { if case .mac(let path) = $0 { path } else { nil } })
                }
            }
            return true
        }
        Task { @MainActor in
            var urls: [URL] = []
            for provider in providers {
                if let url = await Self.url(provider) { urls.append(url) }
            }
            if let row, let click, TreeDrag.paths == [row], urls.count == 1, realPath(urls[0].path) == realPath(row) {
                TreeDrag.paths = []
                return click()
            }
            let paths = TreeDrag.expand(urls).map { realPath($0.path) }
            TreeActions.drop(paths, into: folder, copy: act == .copy, store: store, workspace: workspace, undo: undo)
        }
        return true
    }

    private static func url(_ provider: NSItemProvider) async -> URL? {
        await withCheckedContinuation { continuation in
            _ = provider.loadObject(ofClass: NSURL.self) { object, _ in
                continuation.resume(returning: (object as? NSURL) as URL?)
            }
        }
    }
}

extension Workspace {
    package var storyTreeChosen: [String] { files.map { store in store.chosen.map(store.relative) } ?? [] }

    package func storyTreeMenuIndex(_ relativePath: String, _ title: String) -> Int? {
        guard let store = files else { return nil }
        let path = realPath(folder.appendingPathComponent(relativePath).path)
        let isFolder = store.row(showing: path)?.isFolder ?? false
        return TreeMenu(path: path, isFolder: isFolder, store: store, workspace: self, undo: store.undo).items.firstIndex { $0.title == title }
    }

    package func storyTreeDragChosen(into relativePath: String) {
        guard let store = files, let first = store.chosenTops.first else { return }
        TreeDrag.paths = store.chosenTops
        let sources = TreeDrag.expand([URL(fileURLWithPath: first)]).map(\.path)
        let target = relativePath.isEmpty ? store.root : realPath(folder.appendingPathComponent(relativePath).path)
        TreeActions.drop(sources, into: target, copy: false, store: store, workspace: self, undo: store.undo)
    }

    package func storyTreeDropFromOutside(_ paths: [String], into relativePath: String) {
        guard let store = files else { return }
        let target = relativePath.isEmpty ? store.root : realPath(folder.appendingPathComponent(relativePath).path)
        let sources = paths.map(realPath)
        TreeActions.drop(sources, into: target, copy: TreeActions.fromOutside(sources, store: store), store: store, workspace: self, undo: store.undo)
    }

    package func storyUndo() { files?.undo?.undo() }
    package func storyRedo() { files?.undo?.redo() }

    package var storySearchInclude: String? { search?.include }

    package var storyTerminalFolder: String? { terminals.active?.shell?.folder.path }
}
