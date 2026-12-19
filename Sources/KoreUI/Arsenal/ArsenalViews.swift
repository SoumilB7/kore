import src
import SwiftUI

extension Theme {
    enum Arsenal {
        static let watch = Blue.b200
        static let own = Blue.b300
        static let drive = Blue.b400
        static let device = Blue.royal

        static func color(_ tier: ArsenalTier) -> Color {
            switch tier {
            case .watch: watch
            case .own: own
            case .drive: drive
            case .device: device
            case .full: Theme.warning
            }
        }
    }
}

struct ArsenalTitlebarButton: View {
    let chat: Chat
    let size: CGFloat
    @StateObject private var hovered = Local(false)

    static let symbol = "bolt.horizontal.circle"

    static func shown(_ chat: Chat) -> Bool {
        chat.arsenal != nil || (Arsenal.shared.servicesKept && !chat.services.onBox)
    }

    var body: some View {
        if Self.shown(chat) {
            let tier = chat.arsenal
            OptionMenuButton(source: "arsenal", items: { Arsenal.shared.tierItems(chat) }, chevron: false) {
                Image(systemName: Self.symbol)
                    .font(Chrome.bodyMedium)
                    .foregroundStyle(tier.map(Theme.Arsenal.color) ?? Theme.tertiary)
                    .frame(width: size, height: size)
                    .background(hovered.value ? Theme.surface : .clear, in: RoundedRectangle(cornerRadius: Radius.control))
                    .contentShape(RoundedRectangle(cornerRadius: Radius.control))
            }
            .onHover { hovered.value = $0 }
            .tip("Arsenal · \(tier?.title ?? "Off")")
            .accessibilityLabel("Arsenal")
            .accessibilityValue(tier?.title ?? "Off")
            .storyID(StoryID.Titlebar.arsenal)
            .transition(.asymmetric(insertion: .opacity.animation(Motion.fade), removal: .identity))
        }
    }
}

struct RefusalSettings: View {
    var body: some View {
        let fallback = RefusalFallback.shared
        HStack(spacing: Space.md) {
            Text("Switch models when flagged").font(TextStyle.body).foregroundStyle(Theme.text).lineLimit(1)
            Spacer(minLength: Space.xl)
            Toggle("", isOn: Binding(get: { fallback.on }, set: { fallback.on = $0 }))
                .toggleStyle(.switch)
                .controlSize(.mini)
                .labelsHidden()
                .tint(Theme.accent)
                .accessibilityLabel("Switch models when flagged")
                .storyID(StoryID.Composer.refusalSwitch, press: { fallback.on.toggle() })
        }
        .tip("A turn the model's safeguards refuse goes on with an earlier model, as the CLI picks")
    }
}
