import AppKit
import KoreCore
import src
import SwiftUI

struct LoginMeters: View {
    let state: LoginUsage.State
    let signedOut: Bool
    let now: Date
    var labelWidth: CGFloat = Size.usageTitleMax
    var onBox = false

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xxs) {
            if onBox {
                note("Signed in there, not on this Mac")
            } else if signedOut {
                note("Sign in to see usage")
            } else {
                switch state {
                case .idle: hatched("usage not read").opacity(Theme.unread)
                case .loading: hatched("reading usage")
                case .unavailable: note("Usage unavailable")
                case .ready(let reading, let at):
                    let bars = LoginUsage.bars(reading)
                    if bars.isEmpty {
                        switch reading.account.access {
                        case .perToken: note("Billed per token")
                        default: note("Usage unavailable")
                        }
                    } else {
                        ForEach(bars, id: \.title) { bar in
                            HStack(spacing: Space.md) {
                                Text(UsageText.label(bar.title))
                                    .lineLimit(1).truncationMode(.tail)
                                    .frame(width: labelWidth, alignment: .leading)
                                UsageBar(fraction: UsageText.fraction(bar.used), kore: 0, hatch: 0)
                                    .frame(minWidth: Size.usageBarMin, maxWidth: .infinity)
                                Text("100%").hidden()
                                    .overlay(alignment: .trailing) {
                                        Text(UsageText.percent(bar.used)).foregroundStyle(Theme.secondary)
                                    }
                                    .monospacedDigit().fixedSize()
                                reset(UsageText.resetsShort(bar.resetsAt, now: now))
                            }
                            .tip([UsageText.resetsAt(bar, now: now), UsageText.stamp(at, now: now)].compactMap { $0 }.joined(separator: " · "))
                            .accessibilityElement(children: .ignore)
                            .accessibilityLabel(["\(UsageText.label(bar.title)), \(UsageText.percent(bar.used)) used", UsageText.resets(bar, now: now)].filter { !$0.isEmpty }.joined(separator: ", "))
                        }
                    }
                }
            }
        }
        .font(TextStyle.caption)
        .foregroundStyle(Theme.tertiary)
    }

    static func reset(_ bar: PlanLimit, now: Date) -> String {
        let reset = UsageText.resetsShort(bar.resetsAt, now: now)
        return reset.isEmpty ? "" : "↻ \(reset)"
    }

    private func reset(_ short: String) -> some View {
        HStack(spacing: Space.xxs) {
            Image(systemName: "arrow.clockwise").font(Glyph.chevron)
            Text("88m").hidden()
                .overlay(alignment: .leading) { Text(short) }
        }
        .monospacedDigit()
        .lineLimit(1)
        .fixedSize()
        .opacity(short.isEmpty ? 0 : 1)
    }

    private func hatched(_ said: String) -> some View {
        ForEach(["Session", "Weekly"], id: \.self) { title in
            HStack(spacing: Space.md) {
                Text(title).lineLimit(1).frame(width: labelWidth, alignment: .leading)
                UsageBar(fraction: 0, kore: 1, hatch: 1)
                    .frame(minWidth: Size.usageBarMin, maxWidth: .infinity)
                Text("100%").hidden().monospacedDigit().fixedSize()
                reset("")
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("\(title), \(said)")
        }
    }

    static func labelWidth(_ states: [LoginUsage.State], now: Date) -> CGFloat {
        let font = NSFont.monospacedDigitSystemFont(ofSize: Zoom.pt(11), weight: .regular)
        let names = states.flatMap { state -> [PlanLimit] in
            if case .ready(let reading, _) = state { return LoginUsage.bars(reading) }
            return []
        }
        .map { UsageText.label($0.title) }
        let widest = Set(names + ["Session", "Weekly"]).map { ($0 as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
        return min(ceil(widest) + 2, Size.usageTitleMax)
    }

    private func note(_ words: String) -> some View {
        Text(words).lineLimit(1).truncationMode(.tail)
    }
}
