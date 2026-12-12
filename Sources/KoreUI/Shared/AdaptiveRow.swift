import SwiftUI

struct AdaptiveButtons<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Space.md) {
                Spacer(minLength: 0)
                content
            }
            VStack(alignment: .trailing, spacing: Space.sm) {
                content
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }
}
