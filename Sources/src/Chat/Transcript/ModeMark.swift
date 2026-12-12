import Foundation

package struct ModeMark: Equatable, Sendable {
    package let id: String
    package let label: String
    package let svg: String
    package let iconSize: CGFloat
    package let rung: Rung?

    package init(_ option: ModeOption) {
        id = option.id
        label = option.label
        svg = option.icon
        iconSize = option.iconSize
        rung = option.rung
    }
}
