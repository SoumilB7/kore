import SwiftUI

extension Size {
    enum Link {
        @MainActor static var cardWidth: CGFloat { Zoom.pt(300) }
        @MainActor static var popupWidth: CGFloat { Zoom.pt(240) }
        static let allowDelay: Duration = .milliseconds(700)
        static let deviceAllowDelay: Duration = .seconds(1)
    }

    enum Box {
        @MainActor static var popupWidth: CGFloat { Zoom.pt(260) }
        @MainActor static var agentsWidth: CGFloat { Zoom.pt(340) }
        @MainActor static var lead: CGFloat { Zoom.pt(14) }
        @MainActor static var welcomeButton: CGFloat { Zoom.pt(30) }
        static let welcomeInset: CGFloat = 82
    }
}
