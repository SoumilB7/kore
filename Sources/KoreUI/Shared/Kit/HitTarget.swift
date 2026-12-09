import SwiftUI

enum HitTarget {
    static func reach(width: CGFloat = Size.hitTarget, height: CGFloat = Size.hitTarget) -> EdgeInsets {
        let x = max((Size.hitTarget - width) / 2, 0), y = max((Size.hitTarget - height) / 2, 0)
        return EdgeInsets(top: y, leading: x, bottom: y, trailing: x)
    }
}

extension View {
    func hitTarget(_ reach: EdgeInsets) -> some View {
        padding(reach).contentShape(Rectangle())
    }

    func hitTargetRoom(_ reach: EdgeInsets) -> some View {
        padding(EdgeInsets(top: -reach.top, leading: -reach.leading, bottom: -reach.bottom, trailing: -reach.trailing))
    }
}
