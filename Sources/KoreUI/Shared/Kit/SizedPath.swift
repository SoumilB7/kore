import SwiftUI

// Don't use SwiftUI Canvas: the first one that draws costs the process tens of MB of graphics memory.
struct SizedPath: Shape {
    let make: @Sendable (CGSize) -> Path

    init(_ make: @escaping @Sendable (CGSize) -> Path) { self.make = make }

    func path(in rect: CGRect) -> Path { make(rect.size) }
}
