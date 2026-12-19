import AppKit

extension TranscriptStore {
    var coveredFront: Bool { covered || (!hidden && windowsCovered) }

    func drawCovered() {
        rebuild()
        DispatchQueue.main.async { [weak self] in self?.layOutCovered() }
    }

    private func layOutCovered() {
        guard coveredFront else { return }
        for seen in seenIn.values { seen.window?.contentView?.layoutSubtreeIfNeeded() }
    }
}
