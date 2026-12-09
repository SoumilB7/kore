import AppKit
import src
import SwiftUI

enum TimelineDot: Equatable {
    case plain, success, failure, warning, running
    case agent(index: Int, name: String, status: AgentAvatar.Status, waiting: Bool, background: Bool)
    case mode(ModeMark)
    case sender(String)
    case none
}

struct TimelineItem<Content: View>: View {
    let dot: TimelineDot
    var above = false
    var below = false
    var top = Layout.Timeline.itemPadding
    var bottom = Layout.Timeline.itemPadding
    var rail: Color?
    @ViewBuilder let content: Content

    private typealias T = Layout.Timeline

    var body: some View {
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.leading, T.indent)
            .padding(.top, top)
            .padding(.bottom, bottom)
            .background(alignment: .topLeading) {
                if above || below {
                    TimelineLine(
                        top: above ? 0 : top + T.lineStart,
                        end: below ? nil : T.lineEndTail,
                        width: rail == nil ? Stroke.hairline : Stroke.rail)
                        .fill(rail ?? Theme.timelineLine)
                }
            }
            .overlay(alignment: .topLeading) {
                if dot != .none {
                    TimelineDotView(dot: dot)
                        .offset(x: T.dotX - dotInset, y: top + T.dotY - dotInset)
                }
            }
    }

    private var dotInset: CGFloat {
        if case .agent = dot { return (AgentAvatar.Place.timeline.box - T.dot) / 2 }
        if case .sender = dot { return (TimelineDotView.senderGlyph - T.dot) / 2 }
        return 0
    }
}

struct TimelineLine: Shape {
    let top: CGFloat
    let end: CGFloat?
    var width = Stroke.hairline

    func path(in rect: CGRect) -> Path {
        let bottom = end.map { min($0, rect.height) } ?? rect.height
        guard bottom > top else { return Path() }
        let x = Layout.Timeline.lineX + (Stroke.hairline - width) / 2
        return Path(CGRect(x: x, y: top, width: width, height: bottom - top))
    }
}

struct TimelineDotView: View {
    let dot: TimelineDot

    static var senderGlyph: CGFloat { 12 * Zoom.shared.scale }

    var body: some View {
        switch dot {
        case .agent(let index, let name, let status, let waiting, let background):
            AgentAvatar(index: index, name: name, status: status, waiting: waiting, background: background, place: .timeline)
        case .running:
            BlinkingDot()
        case .mode(let mark):
            mark.icon(Size.modeItemIcon).foregroundStyle(mark.tint ?? Theme.dot)
        case .sender(let glyph):
            Image(systemName: glyph)
                .font(.system(size: 9 * Zoom.shared.scale))
                .foregroundStyle(Theme.tertiary)
                .frame(width: Self.senderGlyph, height: Self.senderGlyph)
                .background(Theme.background)
        default:
            Circle().fill(color).frame(width: Layout.Timeline.dot, height: Layout.Timeline.dot)
        }
    }

    private var color: Color {
        switch dot {
        case .success: Theme.success
        case .failure: Theme.danger
        case .warning: Theme.warning
        default: Theme.dot
        }
    }
}

struct BlinkingDot: View {
    var size = Layout.Timeline.dot

    var body: some View {
        Circle()
            .fill(Theme.dot)
            .frame(width: size, height: size)
            .pulse(low: Motion.blinkLow, period: Motion.blinkPeriod)
    }
}

struct ToolBody: View {
    struct Part: Equatable {
        let label: String
        let text: String
        var isError = false
    }

    let parts: [Part]
    let open: Bool
    var key = ""
    var story: StoryID?
    let toggle: () -> Void

    var body: some View {
        Group {
            if open {
                OpenToolBody(parts: parts, key: key, story: story, toggle: toggle)
            } else {
                ToolGrid(parts: parts) { index, part in ClippedText(text: part.text, isError: part.isError) }
                    .contentShape(Rectangle())
                    .onTapGesture(perform: focus)
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(.isButton)
                    .accessibilityAction { focus() }
                    .storyID(story?.part(.toggle), press: focus)
            }
        }
        .padding(.vertical, Space.bodyMargin)
    }

    private func focus() {
        OpenedMessageText.opening = toolTextKey(key, parts.count - 1)
        toggle()
    }
}

private func toolTextKey(_ key: String, _ index: Int) -> String { "tool-\(key)/\(index)" }

private struct ToolGrid<Cell: View>: View {
    let parts: [ToolBody.Part]
    @ViewBuilder let cell: (Int, ToolBody.Part) -> Cell

    var body: some View {
        Grid(alignment: .topLeading, horizontalSpacing: 0, verticalSpacing: 0) {
            ForEach(Array(parts.enumerated()), id: \.offset) { index, part in
                if index > 0 {
                    Rectangle().fill(Theme.border).frame(height: Stroke.fine).gridCellUnsizedAxes(.horizontal)
                }
                GridRow {
                    Text(part.label)
                        .font(TextStyle.codeSmall)
                        .foregroundStyle(Theme.toolLabel)
                        .padding(Inset.toolLabel)
                        .gridColumnAlignment(.leading)
                    cell(index, part)
                        .padding(Inset.toolRow)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .panel(.toolBody)
    }
}

private struct OpenToolBody: View {
    let parts: [ToolBody.Part]
    let key: String
    let story: StoryID?
    let toggle: () -> Void

    @StateObject private var box = Held(CGRect.zero)
    @StateObject private var closing = Held(false)

    var body: some View {
        ToolGrid(parts: parts) { index, part in
            OpenedMessageText(
                text: part.text, key: textKey(index), box: box, style: .codeSmall,
                lines: Layout.Timeline.toolOpenedLines, keeps: keeps, close: close
            )
            .storyID(story?.part(index == parts.count - 1 ? .open : .input))
        }
        .overlay {
            RoundedRectangle(cornerRadius: Radius.chip).strokeBorder(Theme.accentLine, lineWidth: Stroke.fine)
                .allowsHitTesting(false)
        }
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { box.value = $0 }
    }

    private func textKey(_ index: Int) -> String { toolTextKey(key, index) }

    private var keeps: @MainActor () -> Bool {
        let prefix = "tool-\(key)/"
        return {
            guard let text = NSApp.keyWindow?.firstResponder as? NSTextView, let opened = text.enclosingScrollView as? OpenedMessageView
            else { return false }
            return opened.key.hasPrefix(prefix)
        }
    }

    private func close() {
        guard !closing.value else { return }
        closing.value = true
        toggle()
    }
}

private struct ClippedText: View {
    let text: String
    let isError: Bool

    var body: some View {
        let prefix = TextPrefix.of(text, lines: Size.clipLines, bytes: Size.clipBytes)
        let clip = Self.mayOverflow(prefix)
        Text(prefix.text)
            .font(TextStyle.codeSmall)
            .foregroundStyle(Theme.text)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxHeight: clip ? Size.clip : nil, alignment: .top)
            .clipped()
            .overlay(alignment: .bottom) {
                if clip {
                    LinearGradient(
                        colors: [Theme.surface.opacity(0), Theme.surface], startPoint: .top, endPoint: .bottom)
                        .frame(height: Size.clipFade)
                        .allowsHitTesting(false)
                }
            }
    }

    static func mayOverflow(_ prefix: TextPrefix) -> Bool {
        prefix.truncated || prefix.lines >= 4 || prefix.text.utf8.count > 320
    }
}

extension ModeMark {
    var tint: Color? { rung?.color }

    @MainActor func icon(_ glyph: CGFloat) -> some View {
        let size = glyph * iconSize / 16 * Zoom.shared.scale
        return Image(nsImage: ModeIcons.image(svg)).resizable().aspectRatio(contentMode: .fit)
            .frame(width: size, height: size)
    }
}
