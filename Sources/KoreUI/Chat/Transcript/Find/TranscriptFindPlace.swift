import AppKit

/// Where a match is after a scroll to it was asked for.
enum FindPlacement {
    /// On screen: nothing more to do.
    case shown
    /// Asked to scroll (or a text opened): looked at again a pass later.
    case moved
    /// Its row isn't built and can't be: nothing to do.
    case missing
}

extension TranscriptStore {
    /// Scrolls the current match onto the screen, as little as it can: in an opened text view (a
    /// long message, a tool's box) inside it first; a long message stopped before the match
    /// opens; a row not built yet is scrolled to, and looked at again once it is.
    func placeFindMatch(_ hit: FindHit) -> FindPlacement {
        guard let item = findRow(hit.entry) else { return .missing }
        if let opened = OpenedTexts.view(hit.entry, hit.path) {
            let length = opened.textView.string.utf16.count
            if hit.range.upperBound <= length {
                opened.textView.scrollRangeToVisible(NSRange(location: hit.range.lowerBound, length: hit.range.count))
            }
            if let visible = findVisible(), let responder = selection.responder, opened.window != nil {
                let frame = responder.convert(opened.bounds, from: opened)
                if visible.contains(CGPoint(x: frame.midX, y: frame.minY)) || visible.contains(CGPoint(x: frame.midX, y: frame.maxY)) {
                    return .shown
                }
            }
            findScroll?(item.id, 0.5)
            return .moved
        }
        if let place = selection.findPlace(hit.entry, hit.path, hit.range) {
            if place.hidden {
                openMessageForFind(hit.entry)
                return .moved
            }
            guard let visible = findVisible() else { return .missing }
            if visible.contains(place.rect) { return .shown }
            let at = place.row.height > 0 ? (place.rect.midY - place.row.minY) / place.row.height : 0.5
            findScroll?(item.id, min(max(at, 0), 1))
            return .moved
        }
        findScroll?(item.id, 0.5)
        return .moved
    }
}
