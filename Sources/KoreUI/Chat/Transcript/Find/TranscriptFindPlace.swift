import AppKit

enum FindPlacement {
    case shown
    case moved
    case missing
}

extension TranscriptStore {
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
