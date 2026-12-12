import SwiftUI

extension Size {
    @MainActor static var searchField: CGFloat { Zoom.pt(28) }
    @MainActor static var filterField: CGFloat { Zoom.pt(26) }
}

extension Layout {
    enum Search {
        static let openFiles = 20
        static let leadIn = 24
    }
}
