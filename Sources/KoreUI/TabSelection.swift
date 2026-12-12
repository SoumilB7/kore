import AppKit
import Foundation

extension Workspace {
    enum TabClick: Equatable {
        case select, range, toggle

        static func of(_ modifiers: NSEvent.ModifierFlags?) -> TabClick {
            switch modifiers?.intersection([.shift, .command, .option, .control]) ?? [] {
            case .shift: .range
            case .command: .toggle
            default: .select
            }
        }
    }

    func click(_ tab: ChatTab, _ kind: TabClick) {
        switch kind {
        case .select:
            if tab.id == activeID, tab.agent == nil, let map = tab.chat?.agentMap, map.isOpen { map.close() }
            select(tab)
        case .range: selectRange(to: tab)
        case .toggle: toggleSelected(tab)
        }
    }

    package func isSelected(_ tab: ChatTab) -> Bool { selection.contains(tab.id) }

    var selectedTabs: [ChatTab] {
        selection.isEmpty ? [activeTab] : tabs.filter { selection.contains($0.id) }
    }

    func menuTabs(for tab: ChatTab) -> [ChatTab] {
        selection.count > 1 && selection.contains(tab.id) ? selectedTabs : [tab]
    }

    func selectRange(to tab: ChatTab) {
        let shown = stripTabs
        guard let from = shown.firstIndex(where: { $0.id == activeID }), let to = shown.firstIndex(where: { $0 === tab }) else { return }
        let picked = Set(shown[min(from, to)...max(from, to)].map(\.id))
        setSelection(picked)
    }

    func toggleSelected(_ tab: ChatTab) {
        guard tab.id != activeID, tabs.contains(where: { $0 === tab }) else { return }
        var picked = selection.isEmpty ? [activeID] : selection
        if picked.contains(tab.id) { picked.remove(tab.id) } else { picked.insert(tab.id) }
        setSelection(picked)
    }

    package func storySelect(_ tab: ChatTab) { select(tab) }

    func clearSelection() {
        if !selection.isEmpty { selection = [] }
    }

    private func setSelection(_ picked: Set<UUID>) {
        let value = picked.count > 1 ? picked : []
        if value != selection { selection = value }
        UILog.event("tab-select", ["tabs": String(value.count)])
    }

    func keepSelectionTrue() {
        let open = selection.filter { id in tabs.contains { $0.id == id } }
        let value = open.count > 1 && open.contains(activeID) ? open : []
        if value != selection { selection = value }
    }

    func requestClose(_ many: [ChatTab]) {
        guard many.count > 1 else {
            if let tab = many.first { requestClose(tab, window: isLast(tab)) }
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        if let busy = many.first(where: { $0.agent == nil && $0.chat?.isBusy == true }) {
            switch closeStep(busy, window: false, now: now) {
            case .ask:
                closing = CloseAsk(tab: busy.id, window: false, at: now, many: many.map(\.id))
                return
            case .wait: return
            case .close, .closeWindow: break
            }
        }
        closing = nil
        close(many)
    }

    func close(_ many: [ChatTab]) {
        let batch = UUID()
        closingBatch = batch
        defer { closingBatch = nil }
        UILog.event("tab-select", ["action": "closed", "tabs": String(many.count)])
        for tab in many where tabs.contains(where: { $0 === tab }) { close(tab) }
    }

    @discardableResult
    package func newGroup(with many: [ChatTab]) -> UUID? {
        guard let first = many.first else { return nil }
        let group = newGroup(with: first)
        for tab in many.dropFirst() { add(tab, to: group) }
        return group
    }

    package func add(_ many: [ChatTab], to group: UUID) {
        for tab in many { add(tab, to: group) }
    }

    package func removeFromGroup(_ many: [ChatTab]) {
        for tab in many { removeFromGroup(tab) }
    }

    func moveTabs(_ many: [ChatTab], with tab: ChatTab, to index: Int, group: UUID?) {
        moveTab(tab, to: index, group: group)
        guard let at = many.firstIndex(where: { $0 === tab }) else { return }
        for other in many[..<at] {
            let place = tabs.filter { $0 !== other }.firstIndex { $0 === tab } ?? 0
            moveTab(other, to: place, group: group)
        }
        var previous = tab
        for other in many[(at + 1)...] {
            let place = (tabs.filter { $0 !== other }.firstIndex { $0 === previous } ?? tabs.count - 1) + 1
            moveTab(other, to: place, group: group)
            previous = other
        }
    }

    func add(_ many: [ChatTab], with tab: ChatTab, to group: UUID) {
        add(tab, to: group)
        add(many.filter { $0 !== tab }, to: group)
    }
}
