import Foundation

package struct ModeOption: Identifiable {
    package let id: String
    package let label: String
    package let icon: String
    package let rung: Rung?
    package var listed = true
    package var iconSize: CGFloat = 20

    package var level: Int {
        switch rung {
        case nil: 1
        case .some(let rung) where rung == .plan: 0
        case .some(let rung) where rung == .edits: 2
        case .some(let rung) where rung == .auto: 3
        default: 4
        }
    }
}

package enum Rung: Sendable, Equatable {
    case plan
    case edits
    case auto
    case danger
}
