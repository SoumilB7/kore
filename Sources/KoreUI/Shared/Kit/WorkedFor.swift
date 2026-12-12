import src
import SwiftUI

struct WorkedFor: View {
    let label: String
    var outcome: Outcome?
    var denied = 0
    let isOpen: Bool
    var live = false
    var count: String?
    var now: ModeMark?
    let toggle: () -> Void
    @StateObject private var hovered = Local(false)

    enum Outcome: Equatable { case interrupted, failed }

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: Space.xs) {
                if live {
                    Text(label)
                        .font(TextStyle.body)
                        .foregroundStyle(Theme.text)
                        .lineLimit(1)
                        .pulse(low: Motion.livePulseLow, period: Motion.livePulsePeriod, easing: .easeInEaseOut)
                    if let count {
                        Text(count).font(TextStyle.toolName).foregroundStyle(Theme.liveCount).lineLimit(1)
                            .padding(.leading, Space.sm - Space.xs)
                    }
                } else {
                    Text(label)
                        .foregroundStyle(hovered.value ? Theme.text : Theme.secondary)
                        .lineLimit(1)
                }
                Disclosure(isOpen: isOpen)
                    .foregroundStyle(hovered.value || isOpen ? Theme.secondary : Theme.tertiary)
                if let outcome {
                    Text(outcome == .interrupted ? "· Interrupted" : "· Failed")
                        .foregroundStyle(outcome == .interrupted ? Theme.secondary : Theme.danger)
                        .lineLimit(1)
                }
                if let now {
                    (Text("· now ").foregroundStyle(Theme.tertiary) + Text(now.label).foregroundStyle(now.tint ?? Theme.secondary))
                        .lineLimit(1)
                }
                Spacer(minLength: Space.xs)
                if denied > 0 {
                    HStack(spacing: Space.xs) {
                        Image(systemName: "hand.raised").font(Glyph.small)
                        Text(denied == 1 ? "1 denied action" : "\(denied) denied actions")
                            .font(TextStyle.label)
                            .lineLimit(1)
                    }
                    .foregroundStyle(Theme.secondary)
                    .tip("Denied this turn")
                }
            }
            .font(TextStyle.body)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered.value = $0 }
        .accessibilityHint(Text(isOpen ? "Hides the work" : "Shows the work"))
    }

    static func label(duration: TimeInterval?, items: Int) -> String {
        guard let duration else { return items == 1 ? "1 previous message" : "\(items) previous messages" }
        return "Worked for \(Self.duration(duration))"
    }

    static func duration(_ seconds: TimeInterval) -> String {
        let s = max(1, Int(seconds.rounded()))
        if s < 60 { return "\(s)s" }
        if s < 3600 { return "\(s / 60)m \(s % 60)s" }
        return "\(s / 3600)h \(s % 3600 / 60)m"
    }
}

struct Disclosure: View {
    let isOpen: Bool

    var body: some View {
        Image(systemName: "chevron.right")
            .font(Glyph.chevron)
            .rotationEffect(.degrees(isOpen ? 90 : 0))
            .frame(width: Size.disclosure, height: Size.disclosure)
            .animation(Motion.fade, value: isOpen)
    }
}

struct Rule: View {
    var body: some View {
        Rectangle().fill(Theme.border).frame(height: Stroke.hairline)
    }
}
