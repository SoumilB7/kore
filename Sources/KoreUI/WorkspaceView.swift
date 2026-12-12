import HostClient
import KoreCore
import Observation
import src
import SwiftUI
import KoreModel

struct WorkspaceView: View {
    let workspace: Workspace

    var body: some View {
        let tab = workspace.activeTab
        ZStack {
            ChatView(workspace: workspace, active: tab.agent == nil ? tab.chat : nil)
            if let file = tab.file {
                FileEditorView(document: file, tab: tab, workspace: workspace).id(file.id)
            } else if let chat = tab.chat, let agent = tab.agent {
                AgentTabView(chat: chat, id: agent, workspace: workspace).id(tab.id)
            } else if let board = tab.board {
                BoardView(workspace: workspace, tab: tab, model: board).id(tab.id)
            } else if tab.chat == nil {
                EmptyTab(tab: tab, workspace: workspace).id(tab.id)
            }
        }
    }
}

struct TabBar: View {
    let workspace: Workspace
    let height: CGFloat
    let leadingInset: CGFloat
    let explorerDock: CGFloat?
    @Binding var historyOpen: Bool
    @Binding var clockFrame: CGRect
    private var tabHeight: CGFloat { Size.tab }
    @StateObject private var stripWidth = Local<CGFloat>(0)
    @StateObject private var shown = Held(Local(TabStrip.Shown()))
    @StateObject private var scroller = StripScroller()
    @StateObject private var list = Local<HiddenTabsPlace?>(nil)
    @StateObject private var overflowFrame = Held(CGRect.zero)
    @StateObject private var barFrame = Held(CGRect.zero)
    @StateObject private var stripFrame = Held(CGRect.zero)
    @StateObject private var window = Held<NSWindow?>(nil)
    @StateObject private var tabFrames = Held<[UUID: CGRect]>([:])
    @StateObject private var doubleClicks = Held<Any?>(nil)
    @StateObject private var drag = Local<TabDrag?>(nil)
    @StateObject private var dwell = Held<Dwell?>(nil)
    @StateObject private var groupDrag = Local<GroupDrag?>(nil)
    @StateObject private var chipFrames = Held<[UUID: CGRect]>([:])
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private struct TabDrag: Equatable {
        let id: UUID
        let from: Int
        var dx: CGFloat
        let grab: CGFloat
        var x: CGFloat
        var drop: TabStrip.Drop
        var groupWith: UUID? = nil
    }

    private struct Dwell {
        let id: UUID
        let wait: Task<Void, Never>
    }

    private struct GroupDrag: Equatable {
        let id: UUID
        var dx: CGFloat
    }

    private struct StripLayout {
        let tabs: [ChatTab]
        let chips: [TabStrip.Chip]
    }

    private var layout: StripLayout {
        let groups = workspace.tabGroups
        guard !groups.isEmpty else { return StripLayout(tabs: workspace.tabs, chips: []) }
        let active = workspace.activeID
        var counts: [UUID: Int] = [:]
        for id in groups.member.values { counts[id, default: 0] += 1 }
        var shown: [ChatTab] = []
        var chips: [TabStrip.Chip] = []
        var last: UUID?
        for tab in workspace.tabs {
            let id = groups.member[tab.id]
            let group = groups.group(id)
            if let id, id != last, let group {
                let width = TabGroupChipWidth.of(group, count: counts[id] ?? 0, point: true, dotOnly: false)
                chips.append(TabStrip.Chip(id: id, before: shown.count, named: width, folded: group.folded))
            }
            last = id
            if tab.id == active || group?.folded != true { shown.append(tab) }
        }
        return StripLayout(tabs: shown, chips: chips)
    }

    private func strip(_ layout: StripLayout) -> TabStrip {
        let tabs = layout.tabs
        let asking = workspace.closing.flatMap { closing in tabs.firstIndex { $0.id == closing.tab } }
        return TabStrip(
            count: tabs.count, width: stripWidth.value, asking: asking.flatMap { workspace.asking(tabs[$0]) ? $0 : nil },
            chips: layout.chips)
    }

    private var strip: TabStrip { strip(layout) }

    private func pointer(_ index: Int, grab: CGFloat, translation: CGFloat, _ strip: TabStrip) -> CGFloat {
        strip.minX(index) + grab + translation
    }

    private func grabbed(_ index: Int, at x: CGFloat, _ strip: TabStrip) -> CGFloat {
        let width = strip.width(index)
        let origin = stripFrame.value
        guard origin.width > 0 else { return width / 2 }
        return min(max(x - (origin.minX + strip.minX(index) - scroller.scroll.offset), 0), width)
    }

    private func shift(_ index: Int, _ strip: TabStrip, _ layout: StripLayout) -> CGFloat {
        if let moving = groupDrag.value { return groupShift(tab: index, chip: nil, moving, strip, layout) }
        guard let drag = drag.value else { return 0 }
        let to = drag.drop.place
        let slot = strip.width(drag.from) + Size.tabGap
        if index == drag.from { return drag.dx }
        if drag.from < to, index > drag.from, index <= to { return -slot }
        if drag.from > to, index < drag.from, index >= to { return slot }
        return 0
    }

    private func chipShift(_ k: Int, _ strip: TabStrip, _ layout: StripLayout) -> CGFloat {
        if let moving = groupDrag.value { return groupShift(tab: nil, chip: k, moving, strip, layout) }
        guard let drag = drag.value, strip.chips.indices.contains(k) else { return 0 }
        let to = drag.drop.place
        let before = strip.chips[k].before
        let slot = strip.width(drag.from) + Size.tabGap
        if drag.from < to, before > drag.from, before <= to { return -slot }
        if drag.from > to, before > to, before <= drag.from { return slot }
        return 0
    }

    private func dropGroup(at c: CGFloat, _ strip: TabStrip, _ layout: StripLayout) -> UUID? {
        let groups = workspace.tabGroups
        for (k, chip) in strip.chips.enumerated() {
            var end = strip.chipMaxX(k)
            var i = chip.before
            while i < layout.tabs.count, groups.member[layout.tabs[i].id] == chip.id {
                end = strip.maxX(i)
                i += 1
            }
            if c >= (strip.chipMinX(k) + strip.chipMaxX(k)) / 2, c <= end + Size.tabGap / 2 { return chip.id }
        }
        return nil
    }

    private func insertion(of tab: ChatTab, to: Int, from: Int, _ layout: StripLayout) -> Int {
        let rest = workspace.tabs.filter { $0 !== tab }
        guard to != from, layout.tabs.indices.contains(to) else { return workspace.tabs.firstIndex { $0 === tab } ?? rest.count }
        let index = rest.firstIndex { $0 === layout.tabs[to] } ?? rest.count
        return to > from ? index + 1 : index
    }

    private func endDwell() {
        dwell.value?.wait.cancel()
        dwell.value = nil
    }

    private func reorder(_ tab: ChatTab, at index: Int) -> some Gesture {
        DragGesture(minimumDistance: Size.tabDragStart, coordinateSpace: .global)
            .onChanged { value in
                let board = boardUnder(tab)
                if drag.value?.id != tab.id, board == nil, workspace.menuTabs(for: tab).count == 1 {
                    workspace.select(tab)
                }
                if let board = board?.board {
                    board.hover(value.translation.height > tabHeight ? tab.chat : nil, atGlobal: value.location)
                }
                let layout = layout
                let strip = strip(layout)
                let dx = min(max(value.translation.width, -strip.minX(index)), max(0, strip.content - strip.maxX(index)))
                let grab = drag.value?.id == tab.id ? drag.value?.grab ?? 0 : grabbed(index, at: value.startLocation.x, strip)
                let x = pointer(index, grab: grab, translation: value.translation.width, strip)
                let landing = strip.drop(at: x, from: index)
                var moved = TabDrag(id: tab.id, from: index, dx: dx, grab: grab, x: x, drop: landing, groupWith: drag.value?.groupWith)
                let rest = board == nil ? landing.onto.flatMap { layout.tabs.indices.contains($0) ? layout.tabs[$0] : nil } : nil
                if rest?.id != dwell.value?.id {
                    endDwell()
                    moved.groupWith = nil
                    if let rest {
                        let id = rest.id
                        let wait = Task { @MainActor in
                            try? await Task.sleep(for: Size.TabGroup.dwell)
                            guard !Task.isCancelled, dwell.value?.id == id, drag.value?.id == tab.id else { return }
                            drag.value?.groupWith = id
                        }
                        dwell.value = Dwell(id: id, wait: wait)
                    }
                }
                drag.value = moved
            }
            .onEnded { value in
                endDwell()
                guard let ended = drag.value else { return }
                if let boardTab = boardUnder(tab), let board = boardTab.board {
                    board.hover(nil, atGlobal: .zero)
                    if value.translation.height > tabHeight {
                        drag.value = nil
                        workspace.attach(tab, to: boardTab, drop: board.drop(atGlobal: value.location)?.drop)
                        return
                    }
                }
                let layout = layout
                let strip = strip(layout)
                let many = workspace.menuTabs(for: tab)
                if let id = ended.groupWith, let other = layout.tabs.first(where: { $0.id == id }) {
                    drag.value = nil
                    let made = workspace.group(tab, onto: other)
                    if many.count > 1, let group = workspace.tabGroups.member[other.id] {
                        workspace.add(many.filter { $0 !== other }, with: tab, to: group)
                    }
                    workspace.userTookOver([tab, other] + many)
                    if let made { workspace.editGroup(made) }
                    return
                }
                let to = strip.drop(at: ended.x, from: ended.from).place
                let group = dropGroup(at: ended.x, strip, layout)
                let place = insertion(of: tab, to: to, from: ended.from, layout)
                withAnimation(reduceMotion ? nil : Motion.fade) {
                    if let group, workspace.tabGroups.group(group)?.folded == true, workspace.tabGroups.member[tab.id] != group {
                        workspace.add(many, with: tab, to: group)
                    } else if many.count > 1 {
                        workspace.moveTabs(many, with: tab, to: place, group: group)
                    } else {
                        workspace.moveTab(tab, to: place, group: group)
                    }
                    workspace.userTookOver([tab] + many)
                    drag.value = nil
                }
            }
    }

    private struct Unit {
        let start: CGFloat
        let end: CGFloat
        let tabs: Range<Int>
        let chip: Int?
        let group: UUID?
        var centre: CGFloat { (start + end) / 2 }
    }

    private func units(_ strip: TabStrip, _ layout: StripLayout) -> [Unit] {
        let groups = workspace.tabGroups
        var units: [Unit] = []
        var i = 0
        var k = 0
        while i < layout.tabs.count || k < strip.chips.count {
            if k < strip.chips.count, strip.chips[k].before <= i {
                let id = strip.chips[k].id
                var j = i
                while j < layout.tabs.count, groups.member[layout.tabs[j].id] == id { j += 1 }
                units.append(Unit(start: strip.chipMinX(k), end: j > i ? strip.maxX(j - 1) : strip.chipMaxX(k), tabs: i..<j, chip: k, group: id))
                i = j
                k += 1
            } else {
                units.append(Unit(start: strip.minX(i), end: strip.maxX(i), tabs: i..<(i + 1), chip: nil, group: nil))
                i += 1
            }
        }
        return units
    }

    private func groupTarget(_ moving: GroupDrag, _ units: [Unit]) -> (from: Int, to: Int)? {
        guard let from = units.firstIndex(where: { $0.group == moving.id }) else { return nil }
        let c = units[from].centre + moving.dx
        var to = from
        if moving.dx > 0 {
            for u in stride(from: from + 1, to: units.count, by: 1) where c > units[u].centre { to = u }
        } else if moving.dx < 0 {
            for u in stride(from: from - 1, through: 0, by: -1) where c < units[u].centre { to = u }
        }
        return (from, to)
    }

    private func groupShift(tab: Int?, chip: Int?, _ moving: GroupDrag, _ strip: TabStrip, _ layout: StripLayout) -> CGFloat {
        let units = units(strip, layout)
        guard let (from, to) = groupTarget(moving, units),
            let u = units.firstIndex(where: { unit in tab.map { unit.tabs.contains($0) } ?? (unit.chip == chip) })
        else { return 0 }
        if u == from { return moving.dx }
        let block = units[from].end - units[from].start + Size.tabGap
        if from < to, u > from, u <= to { return -block }
        if from > to, u < from, u >= to { return block }
        return 0
    }

    private func moveGroup(_ id: UUID) -> some Gesture {
        DragGesture(minimumDistance: Size.tabDragStart, coordinateSpace: .global)
            .onChanged { value in
                let strip = strip
                let dx = min(max(value.translation.width, -strip.content), strip.content)
                groupDrag.value = GroupDrag(id: id, dx: dx)
            }
            .onEnded { _ in
                guard let moving = groupDrag.value else { return }
                let layout = layout
                let units = units(strip(layout), layout)
                guard let (from, to) = groupTarget(moving, units), to != from else {
                    groupDrag.value = nil
                    return
                }
                let groups = workspace.tabGroups
                let rest = workspace.tabs.filter { groups.member[$0.id] != id }
                let unit = units[to]
                let first = unit.group.flatMap { g in rest.firstIndex { groups.member[$0.id] == g } }
                    ?? rest.firstIndex { $0 === layout.tabs[unit.tabs.lowerBound] } ?? rest.count
                let last = unit.group.flatMap { g in rest.lastIndex { groups.member[$0.id] == g } } ?? first
                withAnimation(reduceMotion ? nil : Motion.fade) {
                    workspace.moveGroup(id, to: to > from ? last + 1 : first)
                    groupDrag.value = nil
                }
            }
    }

    private var displaced: Chat? {
        guard let board = workspace.activeTab.board, let tile = board.incoming?.preview.displaced else { return nil }
        return board.chats[tile]
    }

    private func boardUnder(_ tab: ChatTab) -> ChatTab? {
        let active = workspace.activeTab
        return active.board != nil && tab.chat != nil && tab.agent == nil && active !== tab ? active : nil
    }

    var body: some View {
        let layout = layout
        let strip = strip(layout)
        HStack(spacing: Size.tabGap) {
            ExplorerButton(workspace: workspace, size: tabHeight).storyID(StoryID.Titlebar.explorer)
            NetworkButton(size: tabHeight, pane: (workspace.devicesOpen, { workspace.devicesOpen.toggle() }))
            let boxButton = workspace.hasBoxButton
            if boxButton, let box = workspace.box { BoxSyncButton(workspace: workspace, box: box, size: tabHeight) }
            if let explorerDock {
                let buttons: CGFloat = boxButton ? 3 : 2
                Color.clear.frame(width: max(0, explorerDock + Space.md - leadingInset - buttons * tabHeight - (buttons + 1) * Size.tabGap), height: 0)
            }
            HStack(spacing: Size.tabGap) {
                if strip.name > 0 {
                    ActiveTabName(tab: workspace.activeTab, workspace: workspace, tint: TabMark.fileTint(workspace.activeTab, in: workspace.files), height: tabHeight)
                        .frame(width: strip.name, alignment: .leading)
                }
                tabs(strip, layout)
                if strip.overflows {
                    OverflowButton(strip: strip, shown: shown.value, tabs: layout.tabs, isOpen: list.value != nil, size: tabHeight, action: toggleList)
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { overflowFrame.value = $0 }
                        .storyID(StoryID.Titlebar.overflow)
                }
            }
            .frame(maxWidth: strip.cap)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { stripWidth.value = $0 }
            .onChange(of: workspace.activeID) { list.value = nil }
            .onChange(of: ActiveSpot(id: workspace.activeID, count: workspace.tabs.count)) { reveal(strip) }
            .onChange(of: strip.overflows) { _, overflows in
                if !overflows { list.value = nil }
            }
            NewTabButton(size: tabHeight) { workspace.newTab() }
                .koreContextMenu("newtab") {
                    [OptionItem("New Tab") { workspace.newTab() }, workspace.newBoardItem] + ChatPasting.menuItems(workspace)
                }
                .storyID(StoryID.Titlebar.newtab)
            Spacer(minLength: Space.xl)
                .overlay {
                    Color.clear.frame(height: tabHeight)
                        .koreContextMenu("strip") {
                            [OptionItem("New Tab") { workspace.newTab() }, workspace.newBoardItem]
                                + ChatPasting.menuItems(workspace, after: workspace.tabs.last)
                        }
                }
            Text(workspace.folder.lastPathComponent)
                .font(Chrome.label)
                .foregroundStyle(Theme.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .layoutPriority(-1)
                .tip(workspace.box?.label ?? workspace.folder.path)
            TrustCue(workspace: workspace)
            OwnCueLine(box: workspace.box?.alias, story: StoryID.Net.titleCue(workspace.box?.alias)).layoutPriority(-1)
            if let paired = workspace.paired { PairedBoxCue(paired: paired) }
            if let chat = workspace.activeTab.chat {
                AgentsButton(chat: chat, height: tabHeight).storyID(StoryID.Titlebar.agents, press: chat.agentMap.toggle)
                CommandsButton(chat: chat, height: tabHeight)
                if workspace.activeTab.agent == nil { ArsenalTitlebarButton(chat: chat, size: tabHeight) }
            }
            if let awake = StayAwake.current {
                StayAwakeButton(awake: awake, size: tabHeight).storyID(StoryID.Titlebar.awake)
            }
            if let mark = workspace.linkMark {
                LinkMarkButton(mark: mark, size: tabHeight)
                    .storyID(StoryID.Link.mark) { LinkPanel.toggleMarkPopup(mark, under: .zero) }
            }
            HistoryButton(isOpen: $historyOpen, frame: $clockFrame, size: tabHeight).storyID(StoryID.Titlebar.history)
        }
        .padding(.leading, leadingInset)
        .padding(.trailing, Space.md)
        .frame(height: height)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { barFrame.value = $0 }
        .overlay(alignment: .topLeading) {
            if let place = list.value {
                HiddenTabsList(
                    allTabs: layout.tabs, workspace: workspace, files: workspace.files, shown: shown.value, groups: workspace.tabGroups,
                    width: place.width, room: place.room, anchor: { overflowFrame.value }, pick: pick,
                    close: { list.value = nil }
                )
                .offset(x: place.x, y: height)
            }
        }
        .overlay(alignment: .topLeading) {
            if let edit = workspace.groupEdit, let k = strip.chips.firstIndex(where: { $0.id == edit.id }) {
                let bar = barFrame.value
                let x = stripFrame.value.minX - bar.minX + strip.chipMinX(k) - scroller.scroll.offset
                TabGroupPopup(
                    workspace: workspace, edit: edit, anchor: { chipFrames.value[edit.id] ?? .zero },
                    close: { if workspace.groupEdit == edit { workspace.groupEdit = nil } }
                )
                .id(edit)
                .offset(x: max(Space.md, min(x, bar.width - Size.TabGroup.popupWidth - Space.md)), y: height)
            }
        }
        .onChange(of: workspace.groupEdit) { _, edit in
            if edit != nil {
                list.value = nil
                historyOpen = false
            }
        }
        .onChange(of: historyOpen) { _, open in if open { list.value = nil } }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResizeNotification)) { notice in
            if let resized = notice.object as? NSWindow, resized === window.value { list.value = nil }
        }
        .background(WindowReader { window in
            self.window.value = window
            watchDoubleClicks(in: window)
        })
        .onDisappear {
            if let monitor = doubleClicks.value { NSEvent.removeMonitor(monitor) }
            doubleClicks.value = nil
        }
        .background {
            Theme.background
                .gesture(WindowDragGesture())
                .allowsWindowActivationEvents(true)
        }
    }

    private func tabs(_ strip: TabStrip, _ layout: StripLayout) -> some View {
        let grouped = !strip.chips.isEmpty
        let resting = drag.value?.groupWith
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Size.tabGap) {
                if grouped {
                    ForEach(items(strip, layout), id: \.id) { item in
                        switch item.kind {
                        case .chip(let k): chip(k, strip, layout)
                        case .tab(let index): tab(index, strip, layout, resting: resting)
                        }
                    }
                } else {
                    ForEach(Array(layout.tabs.enumerated()), id: \.element.id) { index, _ in
                        tab(index, strip, layout, resting: resting)
                    }
                }
            }
            .padding(.vertical, grouped ? Size.TabGroup.line + 1 : 0)
            .background(alignment: .bottomLeading) {
                if grouped { GroupLines(lines: lines(strip, layout)) }
            }
            .background(StripScroller.Finder(scroller: scroller))
        }
        .scrollBounceBehavior(.basedOnSize)
        .onChange(of: strip, initial: true) {
            let shown = shown.value
            scroller.moved = { shown.value = strip.shown($0) }
            shown.value = strip.shown(scroller.scroll)
            reveal(strip)
        }
        .mask { TabStripFade(shown: shown.value) }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { stripFrame.value = $0 }
        .storyID(StoryID.Tabs.strip)
    }

    private struct Item: Identifiable {
        enum Kind { case chip(Int), tab(Int) }
        let id: UUID
        let kind: Kind
    }

    private func items(_ strip: TabStrip, _ layout: StripLayout) -> [Item] {
        guard !strip.chips.isEmpty else { return layout.tabs.indices.map { Item(id: layout.tabs[$0].id, kind: .tab($0)) } }
        var items: [Item] = []
        var k = 0
        for index in 0...layout.tabs.count {
            while k < strip.chips.count, strip.chips[k].before <= index {
                items.append(Item(id: strip.chips[k].id, kind: .chip(k)))
                k += 1
            }
            if index < layout.tabs.count { items.append(Item(id: layout.tabs[index].id, kind: .tab(index))) }
        }
        return items
    }

    private func tab(_ index: Int, _ strip: TabStrip, _ layout: StripLayout, resting: UUID?) -> some View {
        let tab = layout.tabs[index]
        let dragged = drag.value?.id == tab.id
        let groups = workspace.tabGroups
        let outline = resting == tab.id ? (groups.group(of: tab.id)?.color ?? groups.nextColor()) : nil
        return TabItem(
            tab: tab, workspace: workspace, height: tabHeight, label: strip.label, isActive: workspace.activeID == tab.id,
            isSelected: workspace.selection.contains(tab.id), groupTarget: outline)
            .frame(width: strip.width(index))
            .overlay {
                if dragged, let ghost = displaced {
                    GhostTab(chat: ghost, height: tabHeight).offset(x: -shift(index, strip, layout))
                }
            }
            .offset(x: shift(index, strip, layout))
            .zIndex(dragged ? 1 : 0)
            .animation(reduceMotion || dragged ? nil : Motion.fade, value: slideKey(strip, layout))
            .simultaneousGesture(reorder(tab, at: index))
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: {
                tabFrames.value[tab.id] = $0
            }
    }

    private func chip(_ k: Int, _ strip: TabStrip, _ layout: StripLayout) -> some View {
        let chip = strip.chips[k]
        let group = workspace.tabGroups.group(chip.id) ?? TabGroup(id: chip.id, color: .grey)
        let open = !group.folded
        let moving = groupDrag.value?.id == chip.id
        return GroupChip(
            group: group, members: workspace.members(of: chip.id), width: strip.chipWidths[k],
            dotOnly: open && !strip.chipNames, height: tabHeight,
            fold: { withAnimation(reduceMotion ? nil : Motion.fade) { workspace.toggleFold(chip.id) } },
            edit: { workspace.editGroup(chip.id) }
        )
        .offset(x: chipShift(k, strip, layout))
        .zIndex(moving ? 1 : 0)
        .animation(reduceMotion || moving ? nil : Motion.fade, value: slideKey(strip, layout))
        .simultaneousGesture(moveGroup(chip.id))
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { chipFrames.value[chip.id] = $0 }
    }

    private func slideKey(_ strip: TabStrip, _ layout: StripLayout) -> Int? {
        if let moving = groupDrag.value { return groupTarget(moving, units(strip, layout)).map { -1 - $0.to } }
        return drag.value?.drop.place
    }

    private func lines(_ strip: TabStrip, _ layout: StripLayout) -> [GroupLines.Line] {
        let groups = workspace.tabGroups
        return strip.chips.enumerated().compactMap { k, chip in
            var last: Int?
            var i = chip.before
            while i < layout.tabs.count, groups.member[layout.tabs[i].id] == chip.id {
                last = i
                i += 1
            }
            guard let last, let group = groups.group(chip.id) else { return nil }
            let shiftBy = groupDrag.value?.id == chip.id ? groupDrag.value?.dx ?? 0 : 0
            return GroupLines.Line(
                id: chip.id, color: group.color, from: strip.chipMinX(k) + shiftBy + Size.TabGroup.lineInset,
                to: strip.maxX(last) + shiftBy - Size.TabGroup.lineInset)
        }
    }

    private func reveal(_ strip: TabStrip) {
        let id = workspace.activeID
        let (workspace, scroller) = (workspace, scroller)
        let go: @MainActor @Sendable () -> Void = {
            guard workspace.activeID == id, let index = workspace.stripTabs.firstIndex(where: { $0.id == id }), let x = strip.reveal(index, from: scroller.scroll.offset) else { return }
            scroller.scroll(to: x)
        }
        if scroller.content >= strip.content - 0.5 { go() } else { DispatchQueue.main.async(execute: go) }
    }

    private func toggleList() {
        guard list.value == nil else {
            list.value = nil
            return
        }
        let bar = barFrame.value
        let width = min(Size.menuMax, bar.width - 2 * Space.md)
        let x = max(Space.md, min(overflowFrame.value.minX - bar.minX, bar.width - width - Space.md))
        let room = (window.value?.contentView?.bounds.height ?? Layout.Window.minHeight) - height - Space.xxxl
        historyOpen = false
        workspace.activeTab.chat?.closePopups()
        list.value = HiddenTabsPlace(x: x, width: width, room: max(room, tabHeight))
        UILog.event("hidden-tabs", ["count": String(strip.hidden(shown.value.value))])
    }

    private func pick(_ tab: ChatTab) {
        list.value = nil
        UILog.event("hidden-tab-pick", ["tab": tab.id.uuidString])
        workspace.select(tab)
    }
}

extension TabBar {
    fileprivate func watchDoubleClicks(in window: NSWindow?) {
        guard let window, doubleClicks.value == nil else { return }
        let frames = tabFrames
        let area = stripFrame
        let workspace = workspace
        doubleClicks.value = WindowEvents.monitor(.leftMouseDown) { [weak window] event in
            guard let window, event.window === window, event.clickCount == 2, let content = window.contentView else { return event }
            let point = CGPoint(x: event.locationInWindow.x, y: content.bounds.height - event.locationInWindow.y)
            guard area.value.contains(point), let id = frames.value.first(where: { $0.value.contains(point) })?.key,
                let tab = workspace.tabs.first(where: { $0.id == id })
            else { return event }
            workspace.select(tab)
            workspace.keep(tab)
            return nil
        }
    }
}

struct TabStrip: Equatable {
    enum Label { case name, letters, mark }

    struct Chip: Equatable {
        let id: UUID
        let before: Int
        let named: CGFloat
        let folded: Bool
    }

    let count: Int
    let asking: Int?
    let tab: CGFloat
    let label: Label
    let name: CGFloat
    let overflows: Bool
    let visible: CGFloat
    let chips: [Chip]
    let chipNames: Bool
    let chipWidths: [CGFloat]
    private let tabX: [CGFloat]
    private let chipX: [CGFloat]
    private let extra: CGFloat
    let cap: CGFloat

    @MainActor init(count: Int, width: CGFloat, asking: Int? = nil, chips: [Chip] = []) {
        let gap = Size.tabGap
        let n = CGFloat(max(count, 1))
        let asking = asking.flatMap { (0..<count).contains($0) ? $0 : nil }
        let gaps = gap * (n - 1)
        func chipRoom(named: Bool) -> CGFloat {
            chips.reduce(0) { $0 + (named || $1.folded ? $1.named : Size.TabGroup.dotChip) + gap }
        }
        func required(_ tab: CGFloat) -> CGFloat {
            n * tab + gaps + (asking == nil ? 0 : max(0, Size.tabAsking - tab))
        }
        func share(_ room: CGFloat) -> CGFloat {
            if asking != nil, count > 1 { return (room - gaps - Size.tabAsking) / (n - 1) }
            return (room - gaps) / n
        }
        let named = width >= required(Size.tabNamed) + chipRoom(named: true)
        let title = min(Size.tabNameMax, width / 4)
        let name = !named && title >= Size.tabMinWidth ? title : 0
        func fit(_ chipNames: Bool) -> (room: CGFloat, overflows: Bool) {
            var room = width - chipRoom(named: chipNames)
            if name > 0 { room -= name + gap }
            let overflows = room < required(Size.tabLetters)
            if overflows { room -= Size.tabOverflow + gap }
            return (room, overflows)
        }
        var chipNames = true
        var (room, overflows) = fit(true)
        if !named, room < Size.tabLetters {
            chipNames = false
            (room, overflows) = fit(false)
        }
        self.name = name
        self.overflows = overflows
        self.chipNames = chipNames
        self.count = count
        self.asking = asking
        self.chips = chips
        chipWidths = chips.map { chipNames || $0.folded ? $0.named : Size.TabGroup.dotChip }
        let tab: CGFloat
        if !overflows {
            label = named ? .name : .letters
            tab = min(Size.tabMaxWidth, max(Size.tabMinWidth, share(room)))
        } else if room >= Size.tabLetters {
            let fit = max(1, ((room + gap) / (Size.tabLetters + gap)).rounded(.down))
            label = .letters
            tab = min(Size.tabNamed, (room + gap) / fit - gap)
        } else {
            label = .mark
            tab = Size.tabMinWidth
        }
        self.tab = tab
        visible = max(0, room + chipRoom(named: chipNames))
        var tabX: [CGFloat] = []
        var chipX: [CGFloat] = []
        var x: CGFloat = 0
        var next = 0
        let extra = asking == nil ? 0 : max(0, Size.tabAsking - tab)
        for index in 0...max(count, 0) {
            while next < chips.count, chips[next].before <= index {
                chipX.append(x)
                x += chipWidths[next] + gap
                next += 1
            }
            if index < count {
                tabX.append(x)
                x += tab + (index == asking ? extra : 0) + gap
            }
        }
        self.tabX = tabX
        self.chipX = chipX
        self.extra = extra
        cap = CGFloat(count) * (Size.tabMaxWidth + gap) + (asking == nil ? 0 : Size.tabAsking - Size.tabMaxWidth)
            + chips.reduce(0) { $0 + $1.named + gap }
    }

    var named: Bool { label == .name }

    var slot: CGFloat { tab + Size.tabGap }
    func width(_ index: Int) -> CGFloat { index == asking ? tab + extra : tab }
    func minX(_ index: Int) -> CGFloat {
        if tabX.indices.contains(index) { return tabX[index] }
        return index <= 0 ? 0 : content + Size.tabGap
    }
    func maxX(_ index: Int) -> CGFloat { minX(index) + width(index) }
    func chipMinX(_ index: Int) -> CGFloat { chipX.indices.contains(index) ? chipX[index] : 0 }
    func chipMaxX(_ index: Int) -> CGFloat { chipMinX(index) + (chipWidths.indices.contains(index) ? chipWidths[index] : 0) }
    var content: CGFloat {
        let tabs = tabX.last.map { $0 + width(count - 1) } ?? 0
        let chips = chipX.indices.last.map { chipMaxX($0) } ?? 0
        return max(tabs, chips)
    }

    struct Drop: Equatable {
        let place: Int
        let onto: Int?
    }

    func drop(at x: CGFloat, from: Int) -> Drop {
        guard count > 0 else { return Drop(place: 0, onto: nil) }
        let from = min(max(from, 0), count - 1)
        var before = count
        for k in 0..<count {
            let third = width(k) / 3
            if x < minX(k) + third {
                before = k
                break
            }
            if x <= maxX(k) - third {
                guard k != from else { return Drop(place: from, onto: nil) }
                return Drop(place: k > from ? k - 1 : k + 1, onto: k)
            }
        }
        return Drop(place: before > from ? before - 1 : before, onto: nil)
    }


    struct Shown: Equatable {
        var first = 0
        var last = Int.max
        var leading = false
        var trailing = false

        func hides(_ index: Int) -> Bool { index < first || index > last }
    }

    func hidden(_ shown: Shown) -> Int { count - max(0, min(shown.last, count - 1) - shown.first + 1) }

    struct Scroll: Equatable {
        var offset: CGFloat = 0
        var visible: CGFloat = 0
    }

    func shown(_ scroll: Scroll) -> Shown {
        let (offset, visible) = (scroll.offset, scroll.visible)
        let lo = offset - 0.5
        let hi = offset + visible + 0.5
        var first = min(count, max(0, Int((lo / slot).rounded(.up))))
        while first > 0, minX(first - 1) >= lo { first -= 1 }
        while first < count, minX(first) < lo { first += 1 }
        var last = min(count - 1, max(-1, Int(((hi + Size.tabGap) / slot).rounded(.down)) - 1))
        while last + 1 < count, maxX(last + 1) <= hi { last += 1 }
        while last >= 0, maxX(last) > hi { last -= 1 }
        return Shown(first: first, last: last, leading: offset > 0.5, trailing: offset + visible < content - 0.5)
    }

    func reveal(_ index: Int, from offset: CGFloat) -> CGFloat? {
        guard index >= 0, index < count, visible > 0 else { return nil }
        let lo = minX(index) - (index > 0 ? Size.tabFade : 0)
        let hi = maxX(index) + (index < count - 1 ? Size.tabFade : 0)
        var target = offset
        if hi > target + visible { target = hi - visible }
        if lo < target { target = lo }
        target = min(max(target, 0), max(0, content - visible))
        return abs(target - offset) >= 0.5 ? target : nil
    }
}

@MainActor
enum TabTitle {
    static func lead(_ label: TabStrip.Label) -> CGFloat {
        switch label {
        case .name: Space.xl
        case .letters: Space.md
        case .mark: Space.sm
        }
    }

    static func gap(_ label: TabStrip.Label) -> CGFloat { label == .letters ? Space.sm : Space.md }

    static func trail(keepsClose: Bool) -> CGFloat { keepsClose ? Size.closeGlyph + Space.sm + Space.xs : Space.md }

    static func room(_ width: CGFloat, _ label: TabStrip.Label, keepsClose: Bool) -> CGFloat {
        guard label != .mark else { return 0 }
        return width - lead(label) - Size.logoTab - gap(label) - trail(keepsClose: keepsClose && label == .name)
    }
}

@MainActor
private final class StripScroller: ObservableObject {
    var moved: ((TabStrip.Scroll) -> Void)?
    private weak var view: NSScrollView?
    private var observers: [NSObjectProtocol] = []

    var scroll: TabStrip.Scroll {
        guard let clip = view?.contentView else { return TabStrip.Scroll() }
        return TabStrip.Scroll(offset: clip.bounds.minX, visible: clip.bounds.width)
    }

    var content: CGFloat { view?.documentView?.frame.width ?? 0 }

    func scroll(to x: CGFloat) {
        guard let view else { return }
        let clip = view.contentView
        clip.scroll(to: NSPoint(x: x, y: clip.bounds.minY))
        view.reflectScrolledClipView(clip)
    }

    fileprivate func detach() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        view = nil
    }

    fileprivate func attach(_ view: NSScrollView) {
        guard view !== self.view else { return }
        detach()
        self.view = view
        let clip = view.contentView
        clip.postsBoundsChangedNotifications = true
        clip.postsFrameChangedNotifications = true
        observers = [NSView.boundsDidChangeNotification, NSView.frameDidChangeNotification].map { name in
            NotificationCenter.default.addObserver(forName: name, object: clip, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.moved?(self.scroll)
                }
            }
        }
        moved?(scroll)
    }

    struct Finder: NSViewRepresentable {
        let scroller: StripScroller

        func makeNSView(context: Context) -> NSView { Probe(scroller) }
        func updateNSView(_ nsView: NSView, context: Context) {}

        static func dismantleNSView(_ nsView: NSView, coordinator: ()) {
            (nsView as? Probe)?.scroller.detach()
        }

        private final class Probe: NSView {
            let scroller: StripScroller
            init(_ scroller: StripScroller) {
                self.scroller = scroller
                super.init(frame: .zero)
            }

            required init?(coder: NSCoder) { nil }

            override func viewDidMoveToWindow() {
                super.viewDidMoveToWindow()
                if let scroll = enclosingScrollView { scroller.attach(scroll) }
            }

            override func hitTest(_ point: NSPoint) -> NSView? { nil }
        }
    }
}

private struct ActiveSpot: Equatable {
    let id: UUID
    let count: Int
}

private struct HiddenTabsPlace: Equatable {
    let x: CGFloat
    let width: CGFloat
    let room: CGFloat
}

private struct TabStripFade: View {
    @ObservedObject var shown: Local<TabStrip.Shown>

    var body: some View {
        let (leading, trailing) = (shown.value.leading, shown.value.trailing)
        HStack(spacing: 0) {
            LinearGradient(colors: [leading ? .clear : .black, .black], startPoint: .leading, endPoint: .trailing)
                .frame(width: Size.tabFade)
            Rectangle()
            LinearGradient(colors: [.black, trailing ? .clear : .black], startPoint: .leading, endPoint: .trailing)
                .frame(width: Size.tabFade)
        }
    }
}

private struct ActiveTabName: View {
    let tab: ChatTab
    let workspace: Workspace
    let tint: Color?
    let height: CGFloat

    var body: some View {
        HStack(spacing: Space.sm) {
            Text(tab.title)
                .font(tab.isPreview ? Chrome.bodyItalic : Chrome.body)
                .foregroundStyle(tint ?? Theme.text)
                .lineLimit(1)
                .truncationMode(Workspace.forkBase(tab.title) != nil ? .middle : .tail)
            if tab.agent == nil, let left = tab.chat?.reminderLeft {
                ReminderLeft(text: left, story: StoryID.Titlebar.tabName)
            } else {
                ReminderMark(due: ChatReminders.due(tab), story: StoryID.Titlebar.tabName)
            }
        }
            .padding(.horizontal, Space.md)
            .frame(height: height)
            .background {
                if tab.agent == nil, tab.chat?.reminder != nil {
                    RoundedRectangle(cornerRadius: Radius.control).fill(Theme.reminderTint).allowsHitTesting(false)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .tip([tab.title, tab.agent == nil ? ChatReminders.tip(tab.chat) : nil].compactMap { $0 }.joined(separator: "\n"))
            .koreContextMenu("tab") { TabMenu.items(for: tab, in: workspace) }
            .storyID(StoryID.Titlebar.tabName)
    }
}

private struct OverflowButton: View {
    let strip: TabStrip
    @ObservedObject var shown: Local<TabStrip.Shown>
    private var hidden: Int { strip.hidden(shown.value) }
    let tabs: [ChatTab]
    private var due: Bool { tabs.indices.contains { shown.value.hides($0) && ChatReminders.due(tabs[$0]) } }
    let isOpen: Bool
    let size: CGFloat
    let action: () -> Void
    @StateObject private var hovered = Local(false)

    var body: some View {
        Button(action: action) {
            Text("»\(hidden)")
                .font(Chrome.labelDigits)
                .foregroundStyle(due ? Theme.danger : hovered.value || isOpen ? Theme.text : Theme.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
                .frame(width: Size.tabOverflow, height: size)
                .background(hovered.value || isOpen ? Theme.surface : .clear, in: RoundedRectangle(cornerRadius: Radius.control))
                .contentShape(RoundedRectangle(cornerRadius: Radius.control))
        }
        .buttonStyle(.plain)
        .onHover { hovered.value = $0 }
        .tip("Hidden tabs")
        .accessibilityLabel(Text("Hidden tabs"))
        .accessibilityValue(Text("\(hidden)"))
        .background(Color.clear.storyMark(StoryID.Titlebar.hiddenCount(hidden)))
        .background { if due { Color.clear.storyMark(StoryID.Titlebar.overflow.part(.reminder)) } }
    }
}

private struct HiddenTabsList: View {
    let allTabs: [ChatTab]
    let workspace: Workspace
    let files: FilesStore?
    @ObservedObject var shown: Local<TabStrip.Shown>
    var groups = TabGroups()
    private var tabs: [ChatTab] { allTabs.enumerated().compactMap { shown.value.hides($0.offset) ? $0.element : nil } }
    let width: CGFloat
    let room: CGFloat
    let anchor: () -> CGRect
    let pick: (ChatTab) -> Void
    let close: () -> Void
    @StateObject private var lit = Local<Int?>(nil)
    @StateObject private var listHeight = Local<CGFloat>(0)
    @StateObject private var frame = Held(CGRect.zero)
    @StateObject private var window = Held<NSWindow?>(nil)
    @StateObject private var monitor = Held<Any?>(nil)

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(Array(tabs.enumerated()), id: \.element.id) { index, tab in
                        row(tab, lit: (lit.value ?? 0) == index)
                            .highlightRow(StoryID.Titlebar.hiddenTab(tab.id), lit: (lit.value ?? 0) == index) { lit.value = index }
                    }
                }
                .padding(Space.sm)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { listHeight.value = $0 }
            }
            .onChange(of: lit.value) { _, index in
                if let index, tabs.indices.contains(index) { proxy.scrollTo(tabs[index].id) }
            }
        }
        .frame(width: width, height: min(max(listHeight.value, 1), Size.hiddenTabsMax, room))
        .panel(.panel)
        .cornerMarks(Theme.cornerOption)
        .shadow(color: Elevation.floating.color, radius: Elevation.floating.radius, y: Elevation.floating.y)  // lint:allow the one shadow (Elevation.floating)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame.value = $0 }
        .background(WindowReader { window.value = $0 })
        .storyID(StoryID.Titlebar.hiddenTabs)
        .onAppear {
            monitor.value = WindowEvents.monitor([.leftMouseDown, .rightMouseDown, .keyDown]) { handle($0) }
        }
        .onDisappear {
            if let m = monitor.value { NSEvent.removeMonitor(m) }
            monitor.value = nil
        }
    }

    private func row(_ tab: ChatTab, lit: Bool) -> some View {
        Button {
            pick(tab)
        } label: {
            HStack(spacing: Space.md) {
                if let group = groups.group(of: tab.id) {
                    Capsule().fill(Theme.TabGroups.color(group.color)).frame(width: Size.TabGroup.line, height: Size.TabGroup.chipHeight - Space.sm)
                }
                TabMark(tab: tab, active: false, story: StoryID.Titlebar.hiddenTab(tab.id), tint: TabMark.fileTint(tab, in: files))
                Text(tab.title)
                    .font(tab.isPreview ? Chrome.bodyItalic : Chrome.body)
                    .foregroundStyle(TabMark.fileTint(tab, in: files) ?? Theme.text)
                    .lineLimit(1)
                    .truncationMode(Workspace.forkBase(tab.title) != nil ? .middle : .tail)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Space.md)
            .frame(height: Size.Picker.row)
            .background {
                if tab.agent == nil, tab.chat?.reminder != nil {
                    RoundedRectangle(cornerRadius: Radius.chip).fill(Theme.reminderTint).allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverFill(lit, Theme.Row.selected(.surface))
        .koreContextMenu("tab", modal: true) { TabMenu.items(for: tab, in: workspace) }
        .storyID(StoryID.Titlebar.hiddenTab(tab.id))
    }

    private func move(_ step: Int) {
        guard !tabs.isEmpty else { return }
        lit.value = min(max((lit.value ?? 0) + step, 0), tabs.count - 1)
        PointerGate.keyed()
    }

    private func handle(_ event: NSEvent) -> NSEvent? {
        guard let window = window.value, event.window === window, let content = window.contentView else { return event }
        if event.type == .keyDown {
            guard event.modifierFlags.intersection([.command, .control, .option]).isEmpty else {
                close()
                return event
            }
            switch event.keyCode {
            case 53: close()
            case 125: move(1)
            case 126: move(-1)
            case 36, 76: if tabs.indices.contains(lit.value ?? 0) { pick(tabs[lit.value ?? 0]) }
            default:
                close()
                return event
            }
            return nil
        }
        let point = CGPoint(x: event.locationInWindow.x, y: content.bounds.height - event.locationInWindow.y)
        if !frame.value.contains(point), !anchor().contains(point) { close() }
        return event
    }
}

private struct GhostTab: View {
    let chat: Chat
    let height: CGFloat

    var body: some View {
        HStack(spacing: Space.md) {
            ChatLogo(chat: chat, size: Size.logoTab)
            Text(chat.title).font(Chrome.label).foregroundStyle(Theme.secondary).lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, Space.md)
        .frame(height: height)
        .background(Theme.background, in: RoundedRectangle(cornerRadius: Radius.control))
        .overlay {
            RoundedRectangle(cornerRadius: Radius.control)
                .strokeBorder(Theme.Board.dropLine, style: StrokeStyle(lineWidth: Stroke.hairline, dash: Size.Board.slotDash))
        }
        .allowsHitTesting(false)
        .storyMark(StoryID.Board.ghostTab)
    }
}

private struct TabItem: View {
    private static let closeRoom = HitTarget.reach(height: Size.closeGlyph)
    private static let closeReach = EdgeInsets(top: closeRoom.top, leading: 0, bottom: closeRoom.bottom, trailing: Space.sm)

    let tab: ChatTab
    let workspace: Workspace
    let height: CGFloat
    let label: TabStrip.Label
    let isActive: Bool
    var isSelected = false
    var groupTarget: TabGroupColor? = nil
    @StateObject private var hovered = Local(false)

    @StateObject private var closeHovered = Local(false)

    private var dirty: Bool { tab.file?.isDirty == true }

    private var storyKey: StoryID {
        if let file = tab.file { return StoryID.Tabs.file(workspace.relativePath(file.path)) }
        return StoryID.Tabs.tab(tab.id)
    }

    private var movedFrom: String? { tab.agent == nil ? tab.chat.flatMap { ChatPlaces.shared.moved($0)?.alias } : nil }

    private var isReplica: Bool { tab.chat.map { ChatPlaces.shared.replica($0) != nil } ?? false }

    private var help: String {
        if let replica = tab.chat.flatMap({ ChatPlaces.shared.replica($0) }) {
            return "\(tab.title) · on \(replica.name)"
        }
        if let from = movedFrom { return "\(tab.title) · from \(from)" }
        if let file = tab.file {
            if file.notice == .deleted { return "\(tab.title)\nDeleted on disk\n\(file.path)" }
            return "\(tab.title)\n\(file.path)"
        }
        if tab.agent == nil, let imported = tab.chat?.imported { return "\(tab.title) · from \(imported.record.sourceProduct)" }
        if tab.agent != nil { return "\(tab.title)\nSub-agent of “\(tab.chat?.title ?? "")”" }
        return [tab.title, ChatReminders.tip(tab.chat)].compactMap { $0 }.joined(separator: "\n")
    }

    private var duplicateParent: String? {
        guard let file = tab.file else { return nil }
        let others = workspace.tabs.compactMap { other -> [String]? in
            guard other.id != tab.id, let path = other.file?.path, other.file?.name == file.name, path != file.path else { return nil }
            return Array((path as NSString).deletingLastPathComponent.split(separator: "/").map(String.init).reversed())
        }
        guard !others.isEmpty else { return nil }
        let mine = Array((file.path as NSString).deletingLastPathComponent.split(separator: "/").map(String.init).reversed())
        for (depth, folder) in mine.enumerated() where others.allSatisfy({ depth >= $0.count || $0[depth] != folder }) {
            return depth == 0 ? folder : "…/" + folder
        }
        return mine.first
    }

    var body: some View {
        Group {
            if workspace.asking(tab) { question } else { item }
        }
        .frame(height: height)
        .background(
            isActive ? Theme.surface : (isSelected ? Theme.tabSelected : hovered.value ? Theme.tabHover : .clear),
            in: RoundedRectangle(cornerRadius: Radius.control)
        )
        .background {
            if tab.agent == nil, tab.chat?.reminder != nil {
                RoundedRectangle(cornerRadius: Radius.control).fill(Theme.reminderTint).allowsHitTesting(false)
            }
        }
        .overlay {
            if isSelected && !isActive {
                RoundedRectangle(cornerRadius: Radius.control).strokeBorder(Theme.tabSelectedEdge, lineWidth: Stroke.hairline)
                    .allowsHitTesting(false)
                    .storyMark(storyKey.part(.selected))
            }
        }
        .overlay {
            if let color = groupTarget {
                RoundedRectangle(cornerRadius: Radius.control)
                    .fill(Theme.TabGroups.targetFill(color))
                    .overlay {
                        RoundedRectangle(cornerRadius: Radius.control)
                            .strokeBorder(Theme.TabGroups.target(color), style: StrokeStyle(lineWidth: Stroke.emphasis, dash: Size.Board.slotDash))
                    }
                    .allowsHitTesting(false)
                    .transition(.identity)
                    .storyMark(StoryID.TabGroups.target)
            }
        }
        .onHover { hovered.value = $0 }
        .tip(workspace.asking(tab) ? "Closing the tab stops its turn" : help)
        .koreContextMenu("tab") { TabMenu.items(for: tab, in: workspace) }
    }

    private var question: some View {
        HStack(spacing: Space.sm) {
            Text("Stop turn?")
                .font(Chrome.label)
                .foregroundStyle(Theme.text)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 0)
            Button("Stop") { workspace.confirmClose() }
                .smallButton(danger: true)
                .storyID(storyKey.part(.allow))
            Button("Cancel") { workspace.cancelClose() }
                .smallButton()
                .storyID(storyKey.part(.cancel))
        }
        .padding(.leading, Space.xl)
        .padding(.trailing, Space.sm)
        .frame(maxHeight: .infinity)
    }

    private var closeShown: Bool { hovered.value || isActive || dirty }

    private var keepsClose: Bool { label == .name && (isActive || dirty) }

    private var item: some View {
        HStack(spacing: 0) {
            select
            if label == .mark { close }
        }
        .overlay(alignment: .trailing) {
            if label != .mark { close }
        }
    }

    private var select: some View {
        Button {
            let kind = Workspace.TabClick.of(NSApp.currentEvent?.modifierFlags)
            workspace.click(tab, kind)
            if kind == .select, NSApp.mouseClickCount == 2 { workspace.keep(tab) }
        } label: {
            HStack(spacing: TabTitle.gap(label)) {
                TabMark(tab: tab, active: isActive, story: StoryID.Tabs.tab(tab.id), tint: TabMark.fileTint(tab, in: workspace.files))
                    .frame(maxWidth: label == .mark ? .infinity : nil)
                if label == .letters {
                    letters.storyMark(storyKey.part(.title))
                } else if label == .name {
                    name.storyMark(storyKey.part(.title))
                }
            }
            .padding(.leading, TabTitle.lead(label))
            .padding(.trailing, label == .mark ? 0 : TabTitle.trail(keepsClose: keepsClose))
            .frame(maxHeight: .infinity)
            .opacity(isReplica ? 0.5 : 1)
            .animation(Motion.fade, value: isReplica)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .tip(help)
        .accessibilityLabel(tab.title)
        .storyID(storyKey)
    }

    private var name: some View {
        HStack(spacing: Space.md) {
            Text(tab.title)
                .font(tab.isPreview ? Chrome.bodyItalic : Chrome.body)
                .foregroundStyle(TabMark.fileTint(tab, in: workspace.files) ?? (isActive ? Theme.text : Theme.secondary))
                .strikethrough(tab.file?.notice == .deleted)
                .lineLimit(1)
                .truncationMode(Workspace.forkBase(tab.title) != nil ? .middle : .tail)
            if let from = movedFrom {
                Text("from \(from)").font(Chrome.label).foregroundStyle(Theme.tertiary).lineLimit(1).layoutPriority(-1)
            }
            if let parent = duplicateParent {
                Text(parent).font(Chrome.label).foregroundStyle(Theme.tertiary).lineLimit(1).truncationMode(.head)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(UnderClose(shown: closeShown && !keepsClose))
    }

    private var letters: some View {
        Color.clear
            .overlay(alignment: .leading) {
                Text(tab.title)
                    .font(tab.isPreview ? Chrome.bodyItalic : Chrome.body)
                    .foregroundStyle(TabMark.fileTint(tab, in: workspace.files) ?? (isActive ? Theme.text : Theme.secondary))
                    .strikethrough(tab.file?.notice == .deleted)
                    .lineLimit(1)
                    .fixedSize()
            }
            .clipped()
            .modifier(UnderClose(shown: closeShown))
    }

    private var close: some View {
        Button {
            workspace.requestClose(tab)
        } label: {
            Group {
                if dirty && !closeHovered.value {
                    Circle()
                        .fill(isActive ? Theme.text : Theme.secondary)
                        .frame(width: Size.Editor.tabDirty, height: Size.Editor.tabDirty)
                } else {
                    Image(systemName: "xmark")
                        .font(Chrome.glyphClose)
                        .foregroundStyle(Theme.secondary)
                }
            }
            .frame(width: Size.closeGlyph, height: Size.closeGlyph)
            .hitTarget(Self.closeReach)
        }
        .buttonStyle(.plain)
        .hitTargetRoom(Self.closeRoom)
        .onHover { closeHovered.value = $0 }
        .opacity(closeShown ? 1 : 0)
        .tip("Close tab")
        .storyID(storyKey.part(.close), press: { workspace.requestClose(tab) })
    }
}

private struct UnderClose: ViewModifier {
    let shown: Bool

    func body(content: Content) -> some View {
        if shown {
            content.mask {
                HStack(spacing: 0) {
                    Rectangle()
                    LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                        .frame(width: Size.tabTitleFade)
                    Color.clear.frame(width: Size.tabTitleClear)
                }
            }
        } else {
            content
        }
    }
}

@MainActor
enum TabWork {
    enum Kind: Equatable { case idle, working, background }

    static func kind(working: Bool, waitingForNetwork: Bool, approvalWaiting: Bool, commands: Bool) -> Kind {
        if commands, approvalWaiting || (!working && !waitingForNetwork) { return .background }
        return working || waitingForNetwork || commands ? .working : .idle
    }

    static func kind(_ chat: Chat) -> Kind {
        guard chat.hasWork else { return .idle }
        return kind(
            working: chat.isWorking, waitingForNetwork: chat.isWaitingForNetwork,
            approvalWaiting: !chat.approvals.pending.isEmpty, commands: chat.commands.summary.running > 0)
    }

    static func running(_ chat: Chat, agent: String? = nil) -> Bool {
        guard chat.hasWork else { return false }
        guard let agent else {
            return chat.isWorking || chat.isWaitingForNetwork || chat.commands.summary.running > 0
        }
        _ = chat.transcript.agentsVersion
        return chat.transcript.agent(agent)?.status == .running
            || chat.commands.stoppable.contains { $0.owner == .sub(agent) }
    }
}

private struct TabMark: View {
    static let reportsHeldTip = "A report waits for Arsenal"
    let tab: ChatTab
    let active: Bool
    let story: StoryID
    var tint: Color? = nil

    static func fileTint(_ tab: ChatTab, in files: FilesStore?) -> Color? {
        guard let file = tab.file else { return nil }
        if file.notice == .deleted { return Theme.Git.deleted }
        if file.box != nil { return BoxGitHook.state(of: file).map(Theme.Git.color) }
        return files?.state(of: file.path).map(Theme.Git.color)
    }

    var body: some View {
        mark.overlay(alignment: .topTrailing) {
            ReminderMark(due: ChatReminders.due(tab), story: story)
                .offset(x: Size.chipBadge.width, y: Size.chipBadge.height)
        }
    }

    @ViewBuilder private var mark: some View {
        if let file = tab.file {
            FileIconView(name: file.name, color: tint ?? (active ? Theme.text : Theme.secondary))
        } else if let chat = tab.chat {
            let running = TabWork.running(chat, agent: tab.agent)
            if let agent = tab.agent, let info = chat.transcript.agent(agent) {
                AgentAvatar(
                    index: info.index, name: info.name,
                    status: running ? .running : (info.status == .running ? .stopped : info.status),
                    background: info.background, place: .tab)
                    .storyMark(story.part(running ? .working : .done))
            } else if !running, tab.agent == nil, chat.interruptedForResources {
                TabWarning()
                    .tip(TabStopTip.of(chat) ?? "")
                    .storyMark(story.part(.stoppedForResources))
            } else if !running, tab.agent == nil, chat.interruptedByAccount {
                TabWarning()
                    .tip(TabStopTip.of(chat) ?? "")
                    .storyMark(story.part(.stoppedForAccount))
            } else if running, tab.agent == nil, chat.isBusy || chat.isWaitingForNetwork, chat.connection.stuck {
                TabWarning()
                    .tip(chat.connection.word ?? "")
                    .storyMark(story.part(.stuck))
            } else if running, tab.agent == nil, TabWork.kind(chat) == .background {
                let needsYou = !chat.approvals.pending.isEmpty
                BackgroundPrompt(provider: chat.provider, needsYou: needsYou, arsenal: chat.arsenal)
                    .storyMark(story.part(.background))
                    .overlay { if needsYou { Color.clear.storyMark(story.part(.needsYou)) } }
            } else if running {
                ProgressView().controlSize(.small).frame(width: Size.spinner, height: Size.spinner)
                    .colorMultiply(WorkingSpinner.tint(chat.provider, arsenal: chat.arsenal))
                    .storyMark(story.part(.working))
            } else if tab.agent == nil, let left = chat.reminderLeft {
                ReminderLeft(text: left, story: story)
            } else {
                ChatLogo(chat: chat, size: Size.logoTab, story: story)
                    .overlay(alignment: .topTrailing) {
                        if let mark = chat.boxAttention {
                            Circle().fill(mark == .failed ? Theme.danger : Theme.accent).frame(width: Size.dot, height: Size.dot)
                                .offset(x: Size.chipBadge.width, y: Size.chipBadge.height)
                                .storyMark(story.part(mark == .waiting ? .needsYou : .done))
                        } else if chat.arsenalReportsHeld || chat.boxReportsHeld {
                            Circle().fill(Theme.accent).frame(width: Size.dot, height: Size.dot)
                                .offset(x: Size.chipBadge.width, y: Size.chipBadge.height)
                                .tip(Self.reportsHeldTip)
                                .storyMark(story.part(.reportsHeld))
                        }
                    }
            }
        } else if let board = tab.board {
            BoardMark(board: board, active: active, story: story)
        } else {
            BrandMark(height: Size.logoTab, monochrome: true)
                .opacity(Theme.dimmed)
                .frame(width: Size.logoTab, height: Size.logoTab)
                .storyMark(StoryID(.tabs, "empty", key: tab.id.uuidString))
        }
    }
}

private struct BoardMark: View {
    let board: BoardModel
    let active: Bool
    let story: StoryID

    var body: some View {
        let state = board.urgent
        switch state {
        case .working:
            let running = board.orderedChats.filter { TabWork.running($0) }
            if running.allSatisfy({ TabWork.kind($0) == .background }) {
                BackgroundPrompt(provider: running.first?.provider ?? .claude, arsenal: running.first?.arsenal)
                    .storyMark(story.part(.background))
            } else {
                let lead = running.first { TabWork.kind($0) == .working }
                ProgressView().controlSize(.small).frame(width: Size.spinner, height: Size.spinner)
                    .colorMultiply(WorkingSpinner.tint(lead?.provider ?? .claude, arsenal: lead?.arsenal))
                    .storyMark(story.part(.working))
            }
        case .stuck:
            TabWarning().storyMark(story.part(.stuck))
        default:
            Image(systemName: "square.grid.2x2")
                .resizable()
                .scaledToFit()
                .foregroundStyle(state == .waiting ? Theme.accent : state == .failed ? Theme.danger : active ? Theme.text : Theme.secondary)
                .frame(width: Size.logoTab, height: Size.logoTab)
                .overlay(alignment: .topTrailing) {
                    if state == .unseen {
                        Circle().fill(Theme.accent).frame(width: Size.dot, height: Size.dot).offset(x: Size.chipBadge.width, y: Size.chipBadge.height)
                    }
                }
                .storyMark(StoryID(.tabs, "board.\(state)", key: story.raw))
        }
    }
}

private struct TabWarning: View {
    var body: some View {
        Image(systemName: "exclamationmark.triangle.fill")
            .resizable()
            .scaledToFit()
            .foregroundStyle(Theme.warning)
            .frame(width: Size.spinner, height: Size.spinner)
    }
}

private struct NewTabButton: View {
    let size: CGFloat
    let action: () -> Void
    @StateObject private var hovered = Local(false)

    var body: some View {
        Button(action: action) {
            Image(systemName: "plus")
                .font(Chrome.bodyMedium)
                .foregroundStyle(hovered.value ? Theme.text : Theme.secondary)
                .frame(width: size, height: size)
                .background(hovered.value ? Theme.surface : .clear, in: RoundedRectangle(cornerRadius: Radius.control))
                .contentShape(RoundedRectangle(cornerRadius: Radius.control))
        }
        .buttonStyle(.plain)
        .onHover { hovered.value = $0 }
        .tip("New tab (⌘T)")
    }
}

private struct EmptyTab: View {
    let tab: ChatTab
    let workspace: Workspace
    @Environment(\.chatColumn) private var column

    var body: some View {
        let accounts = AccountStore.shared
        let installs = CLIInstalls.shared
        let card = installs.card(for: tab.id)
        let providers = Provider.allCases
        let box = workspace.box
        VStack(spacing: 0) {
            Spacer()
            if box == nil, card == nil, providers.allSatisfy({ accounts.isMissing($0.id) }) {
                Text("Pick one to install, either works")
                    .font(TextStyle.body)
                    .foregroundStyle(Theme.secondary)
                    .padding(.bottom, Space.xxxl)
            }
            VStack(spacing: 0) {
                if let card, let provider = Registry.provider(card.provider) {
                    InstallCard(provider: provider, card: card)
                    Rectangle().fill(Theme.border).frame(height: Stroke.hairline)
                }
                HStack(spacing: Space.md) {
                    ForEach(providers) { provider in
                        let missing = missing(provider, accounts)
                        ProviderButton(provider: provider, missing: missing, elsewhere: box?.alias) {
                            if !missing { workspace.start(provider, in: tab) } else if box == nil { installs.offer(provider.id, in: tab.id) }
                        }
                        .storyID(StoryID.NewTab.provider(provider.id))
                    }
                    if box == nil { UpdateCue() }
                }
                .padding(Space.md)
                .frame(maxWidth: .infinity)
            }
            .overlay(alignment: .top) {
                if case .installing(let progress) = card?.phase { InstallProgressLine(fraction: progress.fraction) }
            }
            .panel(.panel)
            .padding(.horizontal, column.composerPadding)
            .padding(.bottom, Space.xxxl)
            .frame(maxWidth: column.composerMaxWidth)
        }
        .frame(maxWidth: .infinity)
    }

    private func missing(_ provider: Provider, _ accounts: AccountStore) -> Bool {
        guard let box = workspace.box else { return accounts.isMissing(provider.id) }
        return box.connection.providers.first { $0.id == provider.id }?.installed == false
    }
}

private struct ProviderButton: View {
    let provider: Provider
    var missing = false
    var elsewhere: String?
    let action: () -> Void
    @StateObject private var hovered = Local(false)

    var body: some View {
        Button(action: action) {
            HStack(spacing: Space.md) {
                if missing {
                    MissingLogo(provider: provider, size: Size.logoPicker * Zoom.shared.scale, hovered: hovered.value)
                        .storyMark(StoryID.NewTab.missing(provider.id))
                } else {
                    ProviderLogo(provider: provider, size: Size.logoPicker * Zoom.shared.scale)
                }
                Text(provider.name)
                    .font(TextStyle.body)
                    .foregroundStyle(missing && !hovered.value ? Theme.tertiary : Theme.text)
            }
            .padding(.horizontal, Space.xxl)
            .padding(.vertical, Space.md)
            .background(hovered.value ? Theme.surfaceHover : .clear, in: RoundedRectangle(cornerRadius: Radius.control))
            .contentShape(RoundedRectangle(cornerRadius: Radius.control))
        }
        .buttonStyle(.plain)
        .onHover { hovered.value = $0 }
        .disabled(missing && elsewhere != nil)
        .tip(missing ? elsewhere.map { "Not on \($0)" } ?? "Not installed · click to install" : "")
    }
}

// In full screen macOS moves the toolbar into an overlay window that would take the tab bar's clicks.
struct TitleBar: NSViewRepresentable {
    let onFullScreenChange: (Bool) -> Void
    let onReveal: (CGFloat) -> Void

    func makeNSView(context: Context) -> NSView { Hook(onFullScreenChange: onFullScreenChange, onReveal: onReveal) }
    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class Hook: NSView {
        let onFullScreenChange: (Bool) -> Void
        let onReveal: (CGFloat) -> Void
        private var observers: [NSObjectProtocol] = []
        private var revealObservers: [NSObjectProtocol] = []
        private var reveal: CGFloat = 0

        init(onFullScreenChange: @escaping (Bool) -> Void, onReveal: @escaping (CGFloat) -> Void) {
            self.onFullScreenChange = onFullScreenChange
            self.onReveal = onReveal
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { fatalError() }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            guard let window else { return watchReveal(false) }
            sync()
            observe(NSWindow.willEnterFullScreenNotification, of: window) { $0.apply(fullScreen: true) }
            let after = [NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification, NSWindow.didChangeScreenNotification]
            for name in after {
                observe(name, of: window) { $0.sync() }
            }
        }

        private func observe(
            _ name: Notification.Name, of object: AnyObject, into list: ReferenceWritableKeyPath<Hook, [NSObjectProtocol]> = \.observers,
            _ act: @escaping @MainActor (Hook) -> Void
        ) {
            self[keyPath: list].append(
                NotificationCenter.default.addObserver(forName: name, object: object, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { if let self { act(self) } }
                })
        }

        private func sync() {
            guard let window else { return }
            apply(fullScreen: window.styleMask.contains(.fullScreen))
        }

        private func apply(fullScreen: Bool) {
            setToolbar(on: !fullScreen)
            onFullScreenChange(fullScreen)
            watchReveal(fullScreen)
        }

        private func setToolbar(on: Bool) {
            guard let window else { return }
            if on, window.toolbar == nil {
                window.toolbar = NSToolbar(identifier: "kore.titlebar")
                window.toolbarStyle = .unifiedCompact
            } else if !on, window.toolbar != nil {
                window.toolbar = nil
            }
        }

        private func watchReveal(_ on: Bool) {
            revealObservers.forEach(NotificationCenter.default.removeObserver)
            revealObservers = []
            if on, let window, let container = TitleBarReach.container(window), let host = container.window, host !== window {
                container.postsFrameChangedNotifications = true
                observe(NSView.frameDidChangeNotification, of: container, into: \.revealObservers) { $0.measureReveal() }
                for name in [NSWindow.didMoveNotification, NSWindow.didResizeNotification] {
                    observe(name, of: host, into: \.revealObservers) { $0.measureReveal() }
                }
            }
            measureReveal()
        }

        private func measureReveal() {
            let reach = window.flatMap { $0.styleMask.contains(.fullScreen) ? TitleBarReach.of($0) : nil } ?? 0
            guard reach != reveal else { return }
            reveal = reach
            onReveal(reach)
        }
    }
}

@MainActor
package enum TitleBarReach {
    package static func container(_ window: NSWindow) -> NSView? {
        window.standardWindowButton(.closeButton)?.superview?.superview
    }

    package static func of(_ window: NSWindow) -> CGFloat {
        guard let container = container(window), let host = container.window, host !== window else { return 0 }
        let shown = host.convertToScreen(container.convert(container.bounds, to: nil))
            .intersection(host.frame).intersection(window.frame)
        guard !shown.isNull, shown.height >= 0.5 else { return 0 }
        return (window.frame.maxY - shown.minY).rounded()
    }
}

@MainActor
enum TabMenu {
    static func items(for tab: ChatTab, in workspace: Workspace) -> [OptionItem] {
        let many = workspace.menuTabs(for: tab)
        return many.count > 1 ? items(many, in: workspace, at: tab) : items(tab, in: workspace) { rename(tab, in: workspace) }
    }

    static func rename(_ tab: ChatTab, in workspace: Workspace) {
        guard let chat = tab.chat else { return }
        let window = workspace.window
        Task { @MainActor in
            if let name = await KoreAsk.name("Rename chat", current: tab.title, key: "rename-chat", in: window) { chat.rename(name) }
        }
    }

    static func items(_ tab: ChatTab, in workspace: Workspace, rename startRename: @escaping () -> Void) -> [OptionItem] {
        var items: [OptionItem] = []
        if tab.isPreview { items.append(OptionItem("Keep Open") { workspace.keep(tab) }) }
        items += [OptionItem("Rename…", enabled: tab.chat != nil && tab.agent == nil) { startRename() }]
        if let chat = tab.chat, tab.agent == nil {
            items.append(Arsenal.shared.row(chat))
        }
        items += ChatMirrorTabs.menuItems(tab, in: workspace)
        items += ChatMoving.menuItems(tab, in: workspace)
        if tab.chat != nil, tab.agent == nil {
            for boardTab in workspace.boardTabs {
                guard let board = boardTab.board else { continue }
                let size = board.size
                let sections = board.board.sections.map { section in
                    OptionItem(section.name) { workspace.attach(tab, to: boardTab, section: section.id) }
                }
                let new = OptionItem("New Section") {
                    workspace.attach(tab, to: boardTab, drop: .newSection(size.width >= size.height ? .right : .bottom))
                }
                items.append(OptionItem("Attach to \(board.name)", children: sections + [.rule, new]))
            }
        }
        items.append(.rule)
        let groups = workspace.tabGroups
        if groups.member[tab.id] != nil {
            items.append(OptionItem("Remove from Group") { workspace.removeFromGroup(tab) })
        } else {
            items.append(OptionItem("Add to New Group") {
                let made = workspace.newGroup(with: tab)
                workspace.userTookOver([tab])
                workspace.editGroup(made)
            })
            if !groups.groups.isEmpty {
                let into = groups.groups.map { group in
                    OptionItem(group.name.isEmpty ? group.color.rawValue.capitalized : group.name, tint: Theme.TabGroups.color(group.color)) {
                        workspace.add(tab, to: group.id)
                        workspace.userTookOver([tab])
                    }
                }
                items.append(OptionItem("Add to Group", children: into))
            }
        }
        items.append(.rule)
        let clip = ChatPasting.tabItems(tab, in: workspace) + ChatPasting.menuItems(workspace, after: tab)
        if !clip.isEmpty { items += clip + [.rule] }
        items.append(OptionItem("Close Tab") { workspace.requestClose(tab) })
        return items
    }

    static func items(_ many: [ChatTab], in workspace: Workspace, at clicked: ChatTab? = nil) -> [OptionItem] {
        var items: [OptionItem] = []
        let previews = many.filter(\.isPreview)
        if !previews.isEmpty { items.append(OptionItem("Keep Open") { previews.forEach(workspace.keep) }) }
        let chats = many.filter { $0.chat != nil && $0.agent == nil && $0.board == nil }
        if !chats.isEmpty {
            for boardTab in workspace.boardTabs {
                guard let board = boardTab.board else { continue }
                let sections = board.board.sections.map { section in
                    OptionItem(section.name) { for tab in chats { workspace.attach(tab, to: boardTab, section: section.id) } }
                }
                if !sections.isEmpty { items.append(OptionItem("Attach \(chats.count) to \(board.name)", children: sections)) }
            }
        }
        if !items.isEmpty { items.append(.rule) }
        let n = many.count
        let groups = workspace.tabGroups
        items.append(OptionItem("Group \(n) Tabs") {
            let made = workspace.newGroup(with: many)
            workspace.userTookOver(many)
            if let made { workspace.editGroup(made) }
        })
        let into = groups.groups.filter { group in !many.allSatisfy { groups.member[$0.id] == group.id } }.map { group in
            OptionItem(group.name.isEmpty ? group.color.rawValue.capitalized : group.name, tint: Theme.TabGroups.color(group.color)) {
                workspace.add(many, to: group.id)
                workspace.userTookOver(many)
            }
        }
        if !into.isEmpty { items.append(OptionItem("Add \(n) Tabs to Group", children: into)) }
        if many.contains(where: { groups.member[$0.id] != nil }) {
            items.append(OptionItem("Remove from Group") { workspace.removeFromGroup(many) })
        }
        items.append(.rule)
        let paste = ChatPasting.menuItems(workspace, after: clicked)
        if !paste.isEmpty { items += paste + [.rule] }
        items.append(OptionItem("Close \(n) Tabs") { workspace.requestClose(many) })
        return items
    }
}

@MainActor package enum TabStopTip {
    package static func of(_ chat: Chat) -> String? {
        if chat.interruptedForResources { return GuardLines.tabTip(on: chat.resourcesOn) }
        if chat.interruptedByAccount { return "Stopped by an account change" }
        return nil
    }
}

extension Workspace {
    var newBoardItem: OptionItem {
        guard box != nil, !boxLaysOut else { return OptionItem("New Board") { self.newBoard() } }
        return OptionItem("New Board", enabled: false, key: "Mac windows only")
    }
}
