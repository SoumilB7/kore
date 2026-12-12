import src
import SwiftUI

struct ResetSendButton: View {
    let chat: Chat
    @StateObject private var hovered = Local(false)

    var body: some View {
        let waiting = chat.sendsAtReset
        if let at = waiting != nil ? (chat.continuesAt ?? chat.limitReset?.at) : chat.limitReset?.at,
            waiting != nil || chat.canSendAtReset
        {
            TimelineView(.periodic(from: .now, by: Self.tick)) { context in
                let now = context.date
                if waiting != nil || at > now {
                    button(at: at, now: now, waiting: waiting?.since)
                }
            }
        }
    }

    private func button(at: Date, now: Date, waiting since: Date?) -> some View {
        let time = StayAwake.time(at, now: now)
        let press: @MainActor () -> Void = { since == nil ? chat.sendAtReset() : chat.cancelContinue() }
        return Button(action: press) {
            ResetRing(lit: since.map { Self.left(since: $0, at: at, now: now) } ?? 0)
                .foregroundStyle(since != nil ? Theme.accent : hovered.value ? Theme.text : Theme.secondary)
                .frame(width: Size.iconButton, height: Size.iconButton)
                .hoverFill(hovered.value)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovered.value = $0 }
        .tip(since == nil ? "Send at \(time), when the limit resets\nKeeps the Mac awake until then" : "Sends at \(time) · click to take it back")
        .accessibilityLabel(Text(since == nil ? "Send when the limit resets" : "Waiting to send"))
        .accessibilityValue(Text(time))
        .storyID(StoryID.Composer.sendAtReset, press: press)
        .padding(.trailing, Space.md)
    }

    private static let tick: TimeInterval = 15

    static func left(since: Date, at: Date, now: Date) -> Int {
        let whole = at.timeIntervalSince(since)
        guard whole > 0 else { return 0 }
        let left = min(max(at.timeIntervalSince(now) / whole, 0), 1)
        return Int((left * Double(Size.resetRingDots)).rounded(.up))
    }
}

private struct ResetRing: View {
    let lit: Int

    var body: some View {
        ZStack {
            ForEach(0..<Size.resetRingDots, id: \.self) { i in
                Circle()
                    .fill(i < lit ? Theme.accent : Theme.tertiary)
                    .frame(width: Size.resetRingDot, height: Size.resetRingDot)
                    .offset(y: -(Size.resetRing - Size.resetRingDot) / 2)
                    .rotationEffect(.degrees(Double(i) * 360 / Double(Size.resetRingDots)))
            }
            Image(systemName: "arrow.up").font(Glyph.resetArrow)
        }
        .frame(width: Size.resetRing, height: Size.resetRing)
        .accessibilityHidden(true)
    }
}
