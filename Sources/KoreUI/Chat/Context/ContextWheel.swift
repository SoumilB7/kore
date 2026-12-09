import AppKit
import src
import SwiftUI

struct ContextWheel: View {
    let chat: Chat
    @StateObject private var hovered = Local(false)
    @FocusState private var focused: Bool

    var body: some View {
        let context = chat.context
        let card = chat.contextCard
        Button {
            chat.compact()
        } label: {
            ZStack {
                switch Self.face(context) {
                case .spinning:
                    SpinningArc(lineWidth: Size.contextRingStroke)
                case .ring:
                    ContextRing(fraction: context.fraction ?? 0, threshold: context.threshold)
                        .overlay {
                            Image(systemName: "arrow.down.right.and.arrow.up.left")
                                .font(Glyph.contextCompress)
                                .foregroundStyle(Theme.text)
                                .opacity(hovered.value && chat.canCompact ? 1 : 0)
                                .animation(Motion.fade, value: hovered.value && chat.canCompact)
                        }
                }
            }
            .frame(width: Size.contextRing, height: Size.contextRing)
            .frame(width: Size.iconButtonSmall, height: Size.iconButtonSmall)
            .hoverFill(hovered.value && chat.canCompact, Theme.toolHover)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!chat.canCompact)
        .focused($focused)
        .onHover(perform: hover)
        .onChange(of: focused) { _, now in if now { card.open() } }
        .anchorPreference(key: ContextCardAnchor.self, value: .bounds) { card.shown && context.usage != nil ? $0 : nil }
        .accessibilityLabel(Text(Self.accessibility(context)))
        .onAppear {
            if DevSnapshot.contextCard {
                card.open()
                hovered.value = true
            }
        }
        .onDisappear { card.close() }
    }

    enum Face { case spinning, ring }

    static func face(_ context: ContextStore) -> Face { context.compacting ? .spinning : .ring }

    private static func accessibility(_ context: ContextStore) -> String {
        if context.compacting { return "Compacting context" }
        guard let usage = context.usage else { return "Context" }
        guard let window = usage.window, let fraction = context.fraction else {
            return "Context, \(context.usedText) tokens. Compact."
        }
        let percent = (usage.approximate ? "about " : "") + ContextStore.percent(fraction)
        return "Context \(percent) used, \(context.usedText) of \(ContextStore.tokens(window)) tokens. Compact."
    }

    private func hover(_ inside: Bool) {
        hovered.value = inside
        if DevSnapshot.contextCard { return }
        chat.contextCard.wheel(inside)
    }
}

@MainActor @Observable
final class ContextCardPresence {
    private(set) var shown = false
    private(set) var intent = false
    private(set) var dragging = false
    @ObservationIgnored private var onWheel = false
    @ObservationIgnored private var onCard = false
    @ObservationIgnored private var pending: Task<Void, Never>?
    @ObservationIgnored var frames: [CGRect] = []
    @ObservationIgnored var trackFocused = false
    @ObservationIgnored var opening: (() -> Void)?

    func wheel(_ inside: Bool) {
        onWheel = inside
        if inside && !shown { after(Motion.cardDelay) { $0.show() } } else { settle() }
    }

    func card(_ inside: Bool, intent: Bool = false) {
        onCard = inside
        if inside && intent && !self.intent { self.intent = true }
        settle()
    }

    func drag(_ on: Bool, endedInside: Bool = true) {
        dragging = on
        if !on && !endedInside { (onCard, onWheel) = (false, false) }
        settle()
    }

    func open() {
        pending?.cancel()
        show()
    }

    private func show() {
        guard !shown else { return }
        opening?()
        shown = true
    }

    func close() {
        pending?.cancel()
        guard shown else { return }
        (shown, intent, dragging, onCard, onWheel, trackFocused) = (false, false, false, false, false, false)
    }

    private func settle() {
        pending?.cancel()
        guard shown, !onWheel, !onCard, !dragging else { return }
        after(Motion.cardGrace) { $0.close() }
    }

    private func after(_ delay: Double, _ then: @escaping (ContextCardPresence) -> Void) {
        pending?.cancel()
        pending = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled else { return }
            then(self)
        }
    }
}

private struct ContextRing: View {
    let fraction: Double
    let threshold: Double?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            Circle().stroke(Theme.contextRingTrack, lineWidth: Size.contextRingTrack)
            Circle()
                .trim(from: 0, to: fraction)
                .stroke(
                    Theme.contextArc(fraction, threshold: threshold),
                    style: StrokeStyle(lineWidth: Size.contextRingStroke, lineCap: .round)
                )
                .rotationEffect(.degrees(-90))
                .animation(reduceMotion ? nil : Motion.contextArc, value: fraction)
            if let threshold {
                RingTick(at: threshold)
                    .stroke(.black, style: StrokeStyle(lineWidth: Size.contextTick + 2 * Size.contextTickCut, lineCap: .round))
                    .blendMode(.destinationOut)
                RingTick(at: threshold)
                    .stroke(Theme.contextNotch, style: StrokeStyle(lineWidth: Size.contextTick, lineCap: .round))
            }
        }
        .padding(Size.contextRingStroke / 2)
        .compositingGroup()
    }
}

private struct RingTick: Shape {
    let at: Double

    func path(in rect: CGRect) -> Path {
        let angle = at * 2 * .pi
        let radius = rect.width / 2
        let reach = Size.contextRingStroke * 0.9
        func point(_ r: CGFloat) -> CGPoint {
            CGPoint(x: rect.midX + r * sin(angle), y: rect.midY - r * cos(angle))
        }
        var path = Path()
        path.move(to: point(radius - reach))
        path.addLine(to: point(radius + reach))
        return path
    }
}

struct ContextCardAnchor: PreferenceKey {
    static let defaultValue: Anchor<CGRect>? = nil
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) { value = value ?? nextValue() }
}

extension View {
    func contextCard(_ chat: Chat) -> some View {
        overlayPreferenceValue(ContextCardAnchor.self) { anchor in
            GeometryReader { geometry in
                if let anchor {
                    let wheel = geometry[anchor]
                    let origin = geometry.frame(in: .global).origin
                    VStack(alignment: .leading, spacing: 0) {
                        ContextCard(chat: chat)
                        Color.clear
                            .frame(width: wheel.width, height: Size.contextCardGap)
                            .contentShape(Rectangle())
                            .padding(.leading, -Size.contextCardLead)
                    }
                    .onHover { chat.contextCard.card($0) }
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { card in
                        chat.contextCard.frames = [card, wheel.offsetBy(dx: origin.x, dy: origin.y)]
                    }
                    .padding(.leading, max(wheel.minX + Size.contextCardLead, 0))
                    .padding(.bottom, max(geometry.size.height - wheel.minY, 0))
                    .frame(width: geometry.size.width, height: geometry.size.height, alignment: .bottomLeading)
                }
            }
        }
    }
}

private struct ContextCard: View {
    let chat: Chat
    @StateObject private var monitor = Held<Any?>(nil)
    @FocusState private var trackFocused: Bool

    var body: some View {
        let context = chat.context
        let presence = chat.contextCard
        HStack(spacing: Space.xl) {
            if context.compacting {
                Text("Compacting…").foregroundStyle(Theme.secondary)
            } else {
                Text(Self.tokens(context)).foregroundStyle(Theme.text)
            }
            Spacer(minLength: 0)
            readout(context, presence)
        }
        .font(Chrome.labelDigits)
        .lineLimit(1)
        .frame(minWidth: Size.contextCardMinWidth, minHeight: Size.contextCardLine, maxHeight: Size.contextCardLine)
        .fixedSize()
        .padding(.bottom, Space.xxs + Size.contextTrackRow)
        .overlay(alignment: .bottom) {
            ContextTrack(chat: chat, live: presence.intent && !context.compacting)
                .focused($trackFocused)
        }
        .padding(Inset.row)
        .panel(.panel)
        .cornerMarks(Theme.cornerOption)
        .onHover { if $0 { presence.card(true, intent: true) } }
        .onChange(of: trackFocused) { _, now in
            presence.trackFocused = now
            if now { presence.card(true, intent: true) }
        }
        .onAppear {
            monitor.value = WindowEvents.monitor([.leftMouseDown, .rightMouseDown, .keyDown]) {
                Self.handle($0, presence)
            }
        }
        .onDisappear {
            if let m = monitor.value { NSEvent.removeMonitor(m) }
            monitor.value = nil
        }
    }

    private func readout(_ context: ContextStore, _ presence: ContextCardPresence) -> some View {
        let past = chat.status.isRunning && context.pastPoint
        let text: String =
            if let point = context.autoCompactAt {
                past ? "after this turn" : "\(point)%" + (presence.dragging ? Self.at(point, context) : "")
            } else { "Off" }
        return ZStack(alignment: .trailing) {
            ForEach(["after this turn", "90% · 870k"], id: \.self) { widest in
                label(widest).hidden()
            }
            label(text).foregroundStyle(past ? Theme.warning : Theme.secondary)
        }
        .opacity(presence.intent && !context.compacting ? 1 : 0)
        .animation(Motion.fade, value: presence.intent)
    }

    private func label(_ text: String) -> some View {
        HStack(spacing: Space.xs) {
            Image(systemName: "arrow.down.right.and.arrow.up.left").font(Glyph.contextReadout)
            Text(text)
        }
    }

    static func at(_ point: Int, _ context: ContextStore) -> String {
        guard let window = context.usage?.window else { return "" }
        return " · " + ContextStore.tokens(window * point / 100)
    }

    private static func handle(_ event: NSEvent, _ presence: ContextCardPresence) -> NSEvent? {
        if event.type == .keyDown {
            if event.keyCode == 53 {
                presence.close()
                return nil
            }
            if !presence.trackFocused && event.keyCode != 48 { presence.close() }
            return event
        }
        guard let content = event.window?.contentView else { return event }
        let location = CGPoint(x: event.locationInWindow.x, y: content.bounds.height - event.locationInWindow.y)
        if !presence.frames.contains(where: { $0.contains(location) }) { presence.close() }
        return event
    }

    static func tokens(_ context: ContextStore) -> String {
        guard let usage = context.usage else { return "" }
        guard let window = usage.window else { return context.usedText + " tokens" }
        return "\(context.usedText) / \(ContextStore.tokens(window)) tokens"
    }
}

private struct ContextTrack: View {
    let chat: Chat
    let live: Bool
    @StateObject private var frame = Held(CGRect.zero)

    var body: some View {
        let context = chat.context
        let fraction = context.fraction ?? 0
        let point = context.autoCompactAt
        let fill = Theme.contextArc(fraction, threshold: context.threshold)
        let line = live ? Size.contextTrack.intent : Size.contextTrack.rest
        let knob = live ? Size.contextNotch.intent : Size.contextNotch.rest
        let ring = Size.contextKnobRing
        ZStack {
            Self.bar(1, line).fill(Theme.contextTrack)
            if fraction > 0 { Self.bar(fraction, line).fill(fill) }
            if live {
                SizedPath { size in
                    let dot = Size.contextSnap.dot
                    let y = size.height / 2 + Size.contextSnap.drop - dot / 2
                    var dots = Path()
                    for snap in ContextStore.snapPoints {
                        dots.addEllipse(in: CGRect(x: size.width * Double(snap) / 100 - dot / 2, y: y, width: dot, height: dot))
                    }
                    let end = Size.contextTrackEnd
                    dots.addRect(CGRect(x: size.width - end.width, y: size.height / 2 - end.height / 2, width: end.width, height: end.height))
                    return dots
                }
                .fill(Theme.tertiary)
            }
            if point != nil || live {
                Self.knob(point, knob, grown: ring, radius: knob.width / 2 + ring).fill(Theme.surface)
                Self.knob(point, knob, grown: 0, radius: knob.width / 2).fill(point == nil ? Theme.tertiary : Theme.contextNotch)
            }
        }
        .transaction { $0.animation = nil }
        .frame(height: Size.contextTrackRow)
        .contentShape(Rectangle())
        .disabled(context.compacting)
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame.value = $0 }
        .gesture(
            DragGesture(minimumDistance: 0, coordinateSpace: .global)
                .onChanged { drag in
                    if !chat.contextCard.dragging { chat.contextCard.drag(true) }
                    chat.setAutoCompact(Self.snap(drag.location.x, in: frame.value))
                }
                .onEnded { drag in
                    chat.contextCard.drag(false, endedInside: chat.contextCard.frames.contains { $0.contains(drag.location) })
                }
        )
        .focusable()
        .focusEffectDisabled()
        .onKeyPress(keys: [.leftArrow, .downArrow]) { _ in step(-1) }
        .onKeyPress(keys: [.rightArrow, .upArrow]) { _ in step(1) }
        .onKeyPress(keys: [.delete, KeyEquivalent("\u{7F}"), .deleteForward]) { _ in
            chat.setAutoCompact(nil)
            return .handled
        }
        .accessibilityElement()
        .accessibilityLabel(Text("Auto-compact"))
        .accessibilityValue(Text(Self.spoken(context)))
        .accessibilityAdjustableAction { direction in
            _ = step(direction == .increment ? 1 : -1)
        }
        .storyID(StoryID.Composer.context.part(.track))
    }

    private static func bar(_ fraction: Double, _ line: CGFloat) -> SizedPath {
        SizedPath { size in
            Path(
                roundedRect: CGRect(x: 0, y: size.height / 2 - line / 2, width: max(size.width * fraction, line), height: line),
                cornerRadius: line / 2)
        }
    }

    private static func knob(_ point: Int?, _ knob: CGSize, grown: CGFloat, radius: CGFloat) -> SizedPath {
        SizedPath { size in
            let x = min(max(size.width * Double(point ?? 100) / 100, knob.width / 2), size.width - knob.width / 2)
            let body = CGRect(x: x - knob.width / 2, y: size.height / 2 - knob.height / 2, width: knob.width, height: knob.height)
            return Path(roundedRect: body.insetBy(dx: -grown, dy: -grown), cornerRadius: radius)
        }
    }

    static func snap(_ x: CGFloat, in frame: CGRect) -> Int? {
        guard frame.width > 0 else { return nil }
        let percent = Double((x - frame.minX) / frame.width) * 100
        let nearest = (ContextStore.snapPoints + [100]).min { abs(Double($0) - percent) < abs(Double($1) - percent) } ?? 100
        return nearest == 100 ? nil : nearest
    }

    private func step(_ by: Int) -> KeyPress.Result {
        let points = ContextStore.snapPoints.map(Optional.some) + [nil]
        let at = points.firstIndex(of: chat.context.autoCompactAt) ?? points.count - 1
        chat.setAutoCompact(points[min(max(at + by, 0), points.count - 1)])
        return .handled
    }

    private static func spoken(_ context: ContextStore) -> String {
        guard let point = context.autoCompactAt else { return "Off" }
        guard let window = context.usage?.window else { return "\(point) percent" }
        return "\(point) percent, \(window * point / 100 / 1000) thousand tokens"
    }
}
