import SwiftUI

extension Theme {
    enum Ground: Sendable {
        case window, surface
    }

    enum Row {
        static func hover(_ ground: Ground) -> Color { ground == .window ? hoverOnWindow : hoverOnSurface }
        static func selected(_ ground: Ground) -> Color { ground == .window ? surface : surfaceHover }
        static let selectedFocused = accent.opacity(0.16)
        static func hoverQuiet(_ ground: Ground) -> Color { ground == .window ? quietOnWindow : quietOnSurface }

        enum Current {
            static let name = Blue.b200

            static func fill(current: Bool, lit: Bool, pressed: Bool) -> Color? {
                switch (current, lit || pressed) {
                case (true, false): surfaceRaised
                case (true, true): pressed ? surfaceRaisedPressed : surfaceRaisedHover
                case (false, true): pressed ? pressedTint : litTint
                case (false, false): nil
                }
            }

            private static let litTint = Blue.b400.opacity(0.09)
            private static let pressedTint = Blue.b400.opacity(0.17)
        }

        private static let hoverOnWindow = surface.opacity(0.6)
        private static let hoverOnSurface = surfaceHover.opacity(0.6)
        private static let quietOnWindow = surface.opacity(0.3)
        private static let quietOnSurface = surfaceHover.opacity(0.3)
    }
}

private struct ListGroundKey: EnvironmentKey {
    static let defaultValue = Theme.Ground.window
}

extension EnvironmentValues {
    var listGround: Theme.Ground {
        get { self[ListGroundKey.self] }
        set { self[ListGroundKey.self] = newValue }
    }
}
