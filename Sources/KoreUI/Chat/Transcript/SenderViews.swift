import HostClient
import src
import SwiftUI

// A message's sender in the transcript (arsenal-messages.html, message-sender-tag.html): a small
// tag after the box of a message from another chat, and a one-line chip in place of the box for
// Kore's report of a chat's work. The CLI reads the full text; only the view changes.

extension MessageSender {
    /// "11:02 PM".
    var timeShown: String { at.formatted(date: .omitted, time: .shortened) }

    /// Its glyph, seen from a chat on `viewer` (a box's alias; nil: this Mac): a chat bubble on
    /// the same device, else that device's (the Mac, or a box).
    func glyph(seenFrom viewer: String?) -> String {
        if isService { return "gearshape" }
        return switch place(seenFrom: viewer) {
        case .same: "bubble.left"
        case .mac: "laptopcomputer"
        case .box: "server.rack"
        }
    }

    /// Its name, seen from a chat on `viewer`: with its device's after it when that's another
    /// ("Kore-main · Mac", "Deploy · mybox").
    func label(seenFrom viewer: String?) -> String {
        switch place(seenFrom: viewer) {
        case .same: name
        case .mac: "\(name) · Mac"
        case .box(let alias): "\(name) · \(NodeNames.name(alias))"
        }
    }
}

/// "Kore-main" with the chat glyph, after a message's first line; under the pointer it reads
/// "Kore-main · 11:02 PM" in place (no card over the text). A click shows that chat's tab.
struct SenderTag: View {
    let entry: TranscriptStore.Entry
    let sender: MessageSender
    let actions: TranscriptActions
    @StateObject private var hovered = Local(false)

    /// 20 pt at 100%.
    static var height: CGFloat { 20 * Zoom.shared.scale }

    var body: some View {
        let show = actions.showSender
        let sender = sender
        Button { show(sender) } label: { SenderTagLabel(sender: sender, viewer: actions.device, hovered: hovered.value) }
            .buttonStyle(.plain)
            .onHover { hovered.value = $0 }
            .accessibilityLabel(Self.spoken(sender, viewer: actions.device))
            .storyID(StoryID.Transcript.sender(entry.id), press: { show(sender) })
    }

    /// "Sent by Kore-main (10ea5a9b) via Arsenal, 11:02 PM": its short id only here.
    static func spoken(_ sender: MessageSender, viewer: String?) -> String {
        "Sent by \(sender.label(seenFrom: viewer)) (\(sender.short)) via Arsenal, \(sender.timeShown)"
    }
}

/// The tag's look, also where the rail's card starts with it: glyph and name, and the time after
/// them while `hovered`.
struct SenderTagLabel: View {
    let sender: MessageSender
    let viewer: String?
    var hovered = false

    var body: some View {
        HStack(spacing: Space.xs) {
            Image(systemName: sender.glyph(seenFrom: viewer)).font(.system(size: 9 * Zoom.shared.scale))
            Text(sender.label(seenFrom: viewer))
            if hovered { Text("· " + sender.timeShown).foregroundStyle(Theme.secondary) }
        }
        .lineLimit(1)
        .font(TextStyle.caption)
        .foregroundStyle(hovered ? Theme.text : Theme.tertiary)
        .padding(.horizontal, 5 * Zoom.shared.scale)
        .frame(height: SenderTag.height)
        .background(hovered ? Theme.surfaceHover.opacity(0.6) : .clear, in: RoundedRectangle(cornerRadius: Space.sm))
        .fixedSize()
        .contentShape(Rectangle())
    }
}

/// A message's box with its sender's tag: beside the box's first line while there's room for the
/// box beside it (its text's width, or `roomBeside`), else just above the box at its left.
struct TagBeside: SwiftUI.Layout {
    /// The box keeps at least this much width beside the tag before the tag moves above it.
    static let roomBeside: CGFloat = 320
    /// The tag's top, beside the box: level with the box's first line.
    var firstLine: CGFloat = Inset.userBox.top

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard subviews.count == 2 else { return subviews.first?.sizeThatFits(proposal) ?? .zero }
        let (box, tag) = place(proposal, subviews)
        return CGSize(width: max(box.maxX, tag.maxX), height: max(box.maxY, tag.maxY))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard subviews.count == 2 else {
            subviews.first?.place(at: bounds.origin, proposal: proposal)
            return
        }
        let (box, tag) = place(proposal, subviews)
        subviews[0].place(at: CGPoint(x: bounds.minX + box.minX, y: bounds.minY + box.minY), proposal: ProposedViewSize(box.size))
        subviews[1].place(at: CGPoint(x: bounds.minX + tag.minX, y: bounds.minY + tag.minY), proposal: ProposedViewSize(tag.size))
    }

    private func place(_ proposal: ProposedViewSize, _ subviews: Subviews) -> (box: CGRect, tag: CGRect) {
        let width = proposal.width ?? .infinity
        let tag = subviews[1].sizeThatFits(.unspecified)
        let ideal = subviews[0].sizeThatFits(ProposedViewSize(width: nil, height: nil)).width
        let room = width - tag.width - Space.xs
        if room >= min(ideal, Self.roomBeside) {
            let box = subviews[0].sizeThatFits(ProposedViewSize(width: min(ideal, room), height: nil))
            return (CGRect(origin: .zero, size: box), CGRect(origin: CGPoint(x: box.width + Space.xs, y: firstLine), size: tag))
        }
        let box = subviews[0].sizeThatFits(ProposedViewSize(width: width, height: nil))
        return (CGRect(origin: CGPoint(x: 0, y: tag.height + Space.xxs), size: box), CGRect(origin: .zero, size: tag))
    }
}

/// Kore's report of a chat's work, a whisper: one line, never a box. The sender's glyph, the
/// chat's name and how its work ended, then its last line faint and cut. A card waiting is amber
/// with a dot, a CLI that ended red with one; the others neutral. Under the pointer the whole line
/// and its time show in place; a click shows that chat's tab. Narrow, the last line gives way
/// first, then the outcome; the name always shows.
package struct ReportChip: View {
    let entry: TranscriptStore.Entry
    let report: MessageSender
    /// Its place among its row's chips (a wake carries several).
    let index: Int
    /// In a group: the group draws the ground.
    var grouped = false
    let actions: TranscriptActions
    @StateObject private var hovered = Local(false)

    /// The outcome's colour: storylines read it here, not from pixels.
    package enum Tone: String, Sendable { case neutral, warning, danger }

    package static func tone(_ outcome: MessageSender.Outcome?) -> Tone {
        switch outcome {
        case .waitingOnCard: .warning
        case .cliEnded: .danger
        case .endedTurn, .stopped, nil: .neutral
        }
    }

    private var tone: Tone { Self.tone(report.outcome) }

    private var toneColor: Color {
        switch tone {
        case .neutral: Theme.tertiary
        case .warning: Theme.warning
        case .danger: Theme.danger
        }
    }

    package var body: some View {
        let show = actions.showSender
        let report = report
        Button { show(report) } label: { line }
            .buttonStyle(.plain)
            .onHover { hovered.value = $0 }
            .accessibilityLabel(Self.spoken(report, viewer: actions.device))
            .storyID(StoryID.Transcript.report(entry.id, index), press: { show(report) })
    }

    private var line: some View {
        let open = hovered.value
        return HStack(alignment: open ? .firstTextBaseline : .center, spacing: Space.sm) {
            if tone != .neutral {
                Circle().fill(toneColor).frame(width: Space.sm, height: Space.sm)
            }
            Image(systemName: report.glyph(seenFrom: actions.device)).font(.system(size: 10 * Zoom.shared.scale))
            Text(report.label(seenFrom: actions.device)).font(TextStyle.labelMedium).foregroundStyle(open ? Theme.text : Theme.secondary)
                .lineLimit(1).fixedSize().layoutPriority(3)
            if let outcome = report.outcome {
                Text(outcome.rawValue).foregroundStyle(toneColor).lineLimit(1).truncationMode(.tail).layoutPriority(2)
            }
            if open {
                // The whole line and the time, in place: it wraps rather than covering anything.
                Text(([report.last].compactMap { $0 } + [report.timeShown]).map { "· " + $0 }.joined(separator: " "))
                    .fixedSize(horizontal: false, vertical: true).layoutPriority(1)
            } else if let last = report.last {
                Text("· " + last).lineLimit(1).truncationMode(.tail)
            }
        }
        .font(TextStyle.label)
        .foregroundStyle(open ? Theme.secondary : Theme.tertiary)
        .padding(.leading, Space.sm)
        .padding(.trailing, Space.md)
        .padding(.vertical, open ? Space.xxs : 0)
        .frame(minHeight: Self.height)
        .background(open ? Theme.surfaceHover : grouped ? .clear : Theme.surfaceHover.opacity(0.45), in: RoundedRectangle(cornerRadius: Space.sm))
        .contentShape(Rectangle())
    }

    /// The chip's height (22 pt at 100%).
    static var height: CGFloat { 22 * Zoom.shared.scale }

    static func spoken(_ report: MessageSender, viewer: String?) -> String {
        var line = "Report from Kore: \(report.label(seenFrom: viewer)) (\(report.short)) \(report.outcome?.rawValue ?? "")"
        if let last = report.last { line += ", \(last)" }
        return line + ", \(report.timeShown)"
    }
}

/// A Kore row's whispers: the one report a row is, or a wake's several as one tight group.
struct ReportChips: View {
    let entry: TranscriptStore.Entry
    let actions: TranscriptActions

    var body: some View {
        let chips = entry.sender?.chips ?? []
        if chips.count == 1, let report = chips.first {
            ReportChip(entry: entry, report: report, index: 0, actions: actions)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            VStack(alignment: .leading, spacing: 1) {
                ForEach(Array(chips.enumerated()), id: \.offset) { index, report in
                    ReportChip(entry: entry, report: report, index: index, grouped: true, actions: actions)
                }
            }
            .padding(Space.xxs)
            .background(Theme.surfaceHover.opacity(0.45), in: RoundedRectangle(cornerRadius: Space.md))
            .storyID(StoryID.Transcript.reports(entry.id))
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
