import Foundation
import Observation
import src

@MainActor @Observable
final class AgentMapState {
    enum Fold: String, CaseIterable { case done, stopped }

    var isOpen = false
    var selected: String?
    private(set) var seenFailures: Set<String> = []
    var folded: Set<String> = []
    var openEnded: Set<Fold> = []
    var foldCursor: Fold?
    private(set) var reveal: String?
    @ObservationIgnored var opening: (() -> Void)?

    enum Pane: Equatable { case chat, outlived }
    var pane: Pane?
    var openCommand: String?
    var askingStop: String?
    var allFinished = false
    var finishedOpen = false
    static let stopAll = "*all"

    func select(_ id: String) {
        selected = id
        foldCursor = nil
        show(nil)
    }

    func show(_ pane: Pane?) {
        self.pane = pane
        openCommand = nil
        askingStop = nil
        allFinished = false
        finishedOpen = false
    }

    func open(selecting id: String? = nil) {
        if let id {
            select(id)
            reveal = id
        }
        if !isOpen { opening?() }
        isOpen = true
    }

    func close() { isOpen = false }

    func toggle() { isOpen ? close() : open() }

    func toggle(_ fold: Fold) {
        if openEnded.contains(fold) { openEnded.remove(fold) } else { openEnded.insert(fold) }
    }

    func revealed(in fold: Fold?) {
        if let fold { openEnded.insert(fold) }
        reveal = nil
    }

    func markSeen(_ failed: [String]) {
        let new = seenFailures.union(failed)
        if new != seenFailures { seenFailures = new }
    }
}

@MainActor @Observable
final class AgentMapPane {
    static let shared = AgentMapPane()
    private static let key = "agentMapPaneShare"

    var share: Double? = AgentMapPane.stored() {
        didSet { UserDefaults.standard.set(share ?? 0, forKey: Self.key) }
    }

    private static func stored() -> Double? {
        let share = UserDefaults.standard.double(forKey: key)
        return share > 0 ? share : nil
    }

    static func range(in width: CGFloat) -> ClosedRange<CGFloat> {
        let m = Layout.AgentMap.self
        return m.paneDragMin...max(m.paneDragMin, width - m.detailMin)
    }
}
