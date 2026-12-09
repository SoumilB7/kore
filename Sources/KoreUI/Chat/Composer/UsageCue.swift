import Foundation
import KoreCore
import Observation
import SwiftUI

@MainActor @Observable
final class UsageCues {
    static let shared = UsageCues()

    private(set) var shown: [String: UsageCueBook.Cue] = [:]
    private(set) var lastAccount: [String: String] = [:]
    private(set) var tracks: [String: [UsageCueBook.Limit: UsageCueBook.Track]] = [:]

    @ObservationIgnored private var book: UsageCueBook
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let clock: () -> Date
    @ObservationIgnored private var ending: Task<Void, Never>?

    init(defaults: UserDefaults = .standard, clock: @escaping () -> Date = Date.init) {
        self.defaults = defaults
        self.clock = clock
        book = UsageCueBook.load(defaults, now: clock())
    }

    func account(_ cli: String) -> String {
        if case .signedIn(let identity) = AccountStore.shared.status(cli), let hash = PlanSnapshot.account(email: identity.email) {
            return cli + ":" + hash
        }
        return lastAccount[cli] ?? cli
    }

    func cue(_ cli: String) -> UsageCueBook.Cue? { shown[account(cli)] }

    func take(_ cli: String, account: String?, _ readings: [UsageCueBook.Reading]) {
        guard !readings.isEmpty else { return }
        let key = account.map { cli + ":" + $0 } ?? self.account(cli)
        if lastAccount[cli] != key { lastAccount[cli] = key }
        let dismissed = book.dismissed
        for risen in book.take(key, readings) {
            UILog.event("usage-cue-step", ["cli": cli, "limit": risen.limit.kind.rawValue, "step": String(risen.step)])
        }
        if book.dismissed != dismissed { book.save(defaults) }
        update()
    }

    func take(_ cli: String, snapshot: PlanSnapshot?) {
        let account = snapshot?.account.flatMap { $0.hasPrefix("plan:") ? nil : $0 }
        take(cli, account: account, UsageCueBook.Reading.from(snapshot))
    }

    func take(_ cli: String, reading: PlanReading) {
        take(cli, account: PlanSnapshot.account(email: reading.account.email), UsageCueBook.Reading.from(reading))
    }

    func dismiss(_ cli: String) {
        for hid in book.dismiss(account(cli), now: clock()) {
            UILog.event("usage-cue-dismissed", ["cli": cli, "limit": hid.limit.kind.rawValue, "step": String(hid.step)])
        }
        book.save(defaults)
        update()
    }

    func reset() {
        ending?.cancel()
        book = UsageCueBook()
        book.save(defaults)
        (shown, lastAccount, tracks) = ([:], [:], [:])
    }

    private func update() {
        let now = clock()
        var next: [String: UsageCueBook.Cue] = [:]
        for account in book.tracks.keys {
            if let cue = book.cue(account, now: now) { next[account] = cue }
        }
        if next != shown { shown = next }
        if book.tracks != tracks { tracks = book.tracks }
        ending?.cancel()
        guard let end = book.nextEnd(after: now) else { return }
        ending = Task { [weak self] in
            try? await Task.sleep(for: .seconds(max(end.timeIntervalSince(now), 0) + 1))
            guard !Task.isCancelled else { return }
            self?.update()
        }
    }
}

enum UsageCueText {
    static func percent(_ cue: UsageCueBook.Cue) -> String { "\(cue.step)%" }

    static func limit(_ limit: UsageCueBook.Limit) -> String {
        let kind = limit.kind == .fiveHour ? "5-hour" : "Weekly"
        return [kind, limit.scope, "limit"].compactMap { $0 }.joined(separator: " ")
    }

    static func resets(_ cue: UsageCueBook.Cue, now: Date) -> String {
        cue.resetsAt.map { " · resets " + StayAwake.time($0, now: now) } ?? ""
    }

    static func line(_ cue: UsageCueBook.Cue, now: Date) -> String {
        limit(cue.limit) + " " + percent(cue) + resets(cue, now: now)
    }
}

struct UsageCueMark: View {
    let provider: String
    @StateObject private var hovered = Local(false)
    @StateObject private var carded = Local(false)

    var body: some View {
        if let cue = UsageCues.shared.cue(provider) {
            let dismiss: @MainActor () -> Void = { UsageCues.shared.dismiss(provider) }
            Button(action: dismiss) {
                HStack(spacing: Space.sm) {
                    ZStack {
                        if hovered.value {
                            Image(systemName: "xmark")
                                .font(Glyph.usageCueClose)
                                .foregroundStyle(Theme.text)
                                .storyMark(StoryID.Composer.usageCue.part(.close))
                        } else {
                            UsageCueBars(cue: cue)
                        }
                    }
                    .frame(width: Size.usageCueBars.width, height: Size.usageCueBars.height)
                    Text(UsageCueText.percent(cue))
                        .font(TextStyle.label.monospacedDigit())
                        .foregroundStyle(Theme.usageCue(cue.step))
                        .lineLimit(1)
                }
                .padding(.horizontal, Space.md)
                .padding(.vertical, Space.xs)
                .background(hovered.value ? Theme.surfaceRaised : Theme.surfaceHover, in: RoundedRectangle(cornerRadius: Radius.chip))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .fixedSize()
            .onHover(perform: hover)
            .anchorPreference(key: UsageCueCardAnchor.self, value: .bounds) { carded.value ? UsageCueCardAnchor.Shown(anchor: $0, cue: cue) : nil }
            .accessibilityLabel(Text(UsageCueText.line(cue, now: Date())))
            .accessibilityHint(Text("Hides until the next 5%"))
            .storyID(StoryID.Composer.usageCue, press: dismiss)
            .storyAction(StoryID.Composer.usageCue.part(.hover)) {
                hovered.value = true
                carded.value = true
            }
            .onDisappear {
                hovered.value = false
                carded.value = false
            }
        }
    }

    private func hover(_ inside: Bool) {
        hovered.value = inside
        guard inside else {
            carded.value = false
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Motion.cardDelay) { [hovered, carded] in
            MainActor.assumeIsolated { if hovered.value { carded.value = true } }
        }
    }
}

private struct UsageCueBars: View {
    let cue: UsageCueBook.Cue

    var body: some View {
        VStack(spacing: Size.usageCueBarGap) {
            bar(cue.fiveHour)
            bar(cue.weekly)
        }
    }

    private func bar(_ used: Double?) -> some View {
        ZStack {
            Capsule().fill(Theme.usageCueTrack)
            if let used, used > 0 {
                SizedPath { size in
                    Path(
                        roundedRect: CGRect(x: 0, y: 0, width: max(size.width * used, size.height), height: size.height),
                        cornerRadius: size.height / 2)
                }
                .fill(Theme.usageCueBar(used))
            }
        }
        .frame(height: Size.usageCueBar)
    }
}

struct UsageCueCardAnchor: PreferenceKey {
    struct Shown {
        let anchor: Anchor<CGRect>
        let cue: UsageCueBook.Cue
    }

    static let defaultValue: Shown? = nil
    static func reduce(value: inout Shown?, nextValue: () -> Shown?) { value = value ?? nextValue() }
}

extension View {
    func usageCueCard() -> some View {
        overlayPreferenceValue(UsageCueCardAnchor.self) { shown in
            GeometryReader { geometry in
                if let shown {
                    let mark = geometry[shown.anchor]
                    UsageCueCard(cue: shown.cue)
                        .padding(.trailing, max(geometry.size.width - mark.maxX, 0))
                        .padding(.bottom, max(geometry.size.height - mark.minY + Size.contextCardGap, 0))
                        .frame(width: geometry.size.width, height: geometry.size.height, alignment: .bottomTrailing)
                        .allowsHitTesting(false)
                }
            }
        }
    }
}

private struct UsageCueCard: View {
    let cue: UsageCueBook.Cue

    var body: some View {
        let now = Date()
        HStack(spacing: 0) {
            Text(UsageCueText.limit(cue.limit) + " ")
            Text(UsageCueText.percent(cue)).foregroundStyle(Theme.usageCue(cue.step))
            Text(UsageCueText.resets(cue, now: now))
        }
        .font(TextStyle.label.monospacedDigit())
        .foregroundStyle(Theme.text)
        .lineLimit(1)
        .fixedSize()
        .padding(Inset.row)
        .panel(.panel)
        .storyMark(StoryID.Composer.usageCue.part(.card))
    }
}
