import AppKit
import SwiftUI

extension Theme {
    enum Selection {
        static let active = Color(nsColor: dark { .selectedTextBackgroundColor })
        static let inactive = Color(nsColor: dark { .unemphasizedSelectedTextBackgroundColor })
        static func chip(focused: Bool) -> Color { focused ? active : inactive }
        static func imageWash(focused: Bool) -> Color { chip(focused: focused).opacity(0.4) }

        private static func dark(_ color: @escaping @Sendable () -> NSColor) -> NSColor {
            NSColor(name: nil) { _ in
                var resolved = color()
                NSAppearance(named: .darkAqua)?.performAsCurrentDrawingAppearance {
                    resolved = color().usingColorSpace(.sRGB) ?? color()
                }
                return resolved
            }
        }
    }
}

extension Layout {
    enum Selection {
        static let dragStart: CGFloat = 3
        static let autoscrollInterval: TimeInterval = 1.0 / 60
        static let autoscrollMin: CGFloat = 2
        static let autoscrollMax: CGFloat = 40
        static let layoutCache = 96
        static let offscreenRows = 200
    }
}

extension Layout {
    enum Find {
        static let topMargin: CGFloat = 72
        static let bottomMargin: CGFloat = 24
        static let barTop: CGFloat = 8
        static let barTrailing: CGFloat = 28
        static let gapRow: CGFloat = 36
    }
}
