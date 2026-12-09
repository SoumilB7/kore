import AppKit
import KoreCore
import SwiftUI

struct RendererState: View {
    var symbol = "doc"
    let title: String
    let line: String
    var buttons: [(String, () -> Void)] = []

    var body: some View {
        VStack(spacing: Space.md) {
            Image(systemName: symbol).font(Chrome.glyphState).foregroundStyle(Theme.tertiary)
            Text(title).font(Chrome.bodyMedium).foregroundStyle(Theme.text).multilineTextAlignment(.center)
            Text(line).font(Chrome.label).foregroundStyle(Theme.secondary).multilineTextAlignment(.center)
                .lineLimit(2)
            HStack(spacing: Space.md) {
                ForEach(Array(buttons.enumerated()), id: \.offset) { _, button in
                    Button(button.0, action: button.1).buttonStyle(SubtleButtonStyle()).storyID(StoryID.Editor.rendererState(button.0))
                }
            }
        }
        .frame(maxWidth: Size.Editor.stateWidth)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    static func tooLarge(_ file: FileInfo, context: RendererContext, asText: Bool = true) -> RendererState {
        RendererState(
            title: "\(file.url.lastPathComponent) is \(FileEditorView.size(Int(file.size))).",
            line: asText ? "Large files open as plain text." : "Too large to show here.",
            buttons: asText
                ? [("Open as Text", context.openAsText), ("Reveal in Finder", { reveal(file.url) })]
                : [("Open with Default App", { StoryHost.open(file.url) }), ("Reveal in Finder", { reveal(file.url) })])
    }

    static func cantRender(_ file: FileInfo, reason: String, context: RendererContext, hasRaw: Bool) -> RendererState {
        var buttons: [(String, () -> Void)] = []
        if hasRaw { buttons.append(("Show Source", context.showSource)) }
        buttons.append((SafeOpen.defaultAppTitle(file.url), { SafeOpen.openWithDefaultApp(file.url, in: nil) }))
        return RendererState(title: "Kore can't show this file.", line: reason, buttons: buttons)
    }

    static func reveal(_ url: URL) { StoryHost.reveal([url]) }
}

struct RendererLoading: View {
    @StateObject private var shown = Local(false)

    var body: some View {
        ZStack {
            if shown.value {
                ProgressView().controlSize(.small).frame(width: Size.spinner, height: Size.spinner)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task {
            try? await Task.sleep(for: .seconds(Motion.loadingDelay))
            shown.value = true
        }
    }
}

enum Loaded<Value> {
    case loading
    case ready(Value)
    case tooLarge
    case failed(String)
}

func readText(_ url: URL) async throws -> String {
    try await Task.detached(priority: .userInitiated) {
        let data = try FileBytes.mapped(url, cap: Limit.renderBytes).get()
        return TextDecoding.decode(data)?.text ?? String(decoding: data, as: UTF8.self)
    }.value
}

struct PreviewSourceSwitch: View {
    let rendering: FileRendering

    var body: some View {
        HStack(spacing: 0) {
            segment("Preview", selected: !rendering.showsRaw) { rendering.showsRaw = false }
            Rectangle().fill(Theme.border).frame(width: Stroke.hairline)
            segment("Source", selected: rendering.showsRaw) { rendering.showsRaw = true }
        }
        .frame(height: Size.Segment.height)
        .clipShape(RoundedRectangle(cornerRadius: Radius.chip))
        .overlay(RoundedRectangle(cornerRadius: Radius.chip).strokeBorder(Theme.border, lineWidth: Stroke.hairline))
        .fixedSize()
    }

    private func segment(_ title: String, selected: Bool, action: @escaping () -> Void) -> some View {
        SwitchSegment(title: title, selected: selected, action: action)
            .tip(selected ? title : (title == "Preview" ? "Show Preview (⇧⌘V)" : "Show Source (⇧⌘V)"))
    }
}

private struct SwitchSegment: View {
    let title: String
    let selected: Bool
    let action: () -> Void
    @StateObject private var hovered = Local(false)

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(Chrome.caption)
                .foregroundStyle(selected || hovered.value ? Theme.text : Theme.secondary)
                .padding(.horizontal, Size.Segment.padding)
                .frame(maxHeight: .infinity)
                .background(selected ? Theme.surfaceHover : .clear)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(selected ? nil : KeyboardShortcut("v", modifiers: [.command, .shift]))
        .onHover { hovered.value = $0 }
    }
}

struct RendererFacts: View {
    let facts: [String]

    var body: some View {
        HStack(spacing: Space.xl) {
            Spacer(minLength: 0)
            ForEach(Array(facts.enumerated()), id: \.offset) { _, fact in
                Text(fact).font(Chrome.captionDigits).foregroundStyle(Theme.secondary).lineLimit(1)
            }
        }
        .padding(.horizontal, Size.Editor.statusInset)
        .frame(height: Size.Editor.statusRow)
    }
}

struct RendererNotice: View {
    let message: String
    var point = Theme.warning
    var action: (title: String, run: () -> Void)?

    var body: some View {
        HStack(spacing: Space.md) {
            Circle().fill(point).frame(width: Size.statusPoint, height: Size.statusPoint)
            Text(message).font(Chrome.label).foregroundStyle(Theme.text).lineLimit(1)
            Spacer(minLength: Space.md)
            if let action {
                Button(action.title, action: action.run).buttonStyle(SubtleButtonStyle()).storyID(StoryID.Editor.rendererNotice)
            }
        }
        .padding(.horizontal, Size.Editor.pathInset)
        .frame(height: Size.Editor.notice)
        .background(Theme.surface)
        .overlay(alignment: .bottom) { Rule() }
    }
}

@MainActor enum RenderTiming {
    static let on = ProcessInfo.processInfo.environment["KORE_TIME_RENDER"] == "1"
    private static var start: ContinuousClock.Instant?

    static func begin() {
        guard on else { return }
        start = .now
    }

    static func ready(_ id: String) {
        guard on, let start else { return }
        self.start = nil
        let ready = ContinuousClock.now - start
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, false, CFIndex.max) { _, _ in
            let frame = ContinuousClock.now - start
            FileHandle.standardError.write(Data("RENDER \(id) ready=\(ms(ready)) frame=\(ms(frame))\n".utf8))
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    }

    private nonisolated static func ms(_ duration: Duration) -> String {
        let value = Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
        return String(format: "%.1f", value)
    }
}

@MainActor final class RowPlace {
    fileprivate nonisolated static let space = "renderer.rows"
    fileprivate var tops: [Int: CGFloat] = [:]
    fileprivate var offset: CGFloat = 0
    fileprivate var left: (row: Int, into: CGFloat)?
    fileprivate var pending: (row: Int, into: CGFloat, sought: Bool)?
    fileprivate var scroll: (CGFloat) -> Void = { _ in }

    var current: (row: Int, into: CGFloat)? {
        guard offset > 0.5, let top = tops.filter({ $0.value <= offset + 0.5 }).max(by: { $0.value < $1.value }) else { return nil }
        return (top.key, offset - top.value)
    }

    fileprivate func reported(_ row: Int, top: CGFloat) {
        tops[row] = top
        guard let pending, pending.sought, pending.row == row else { return }
        self.pending = nil
        scroll(top + pending.into)
    }
}

@MainActor protocol PlacedRenderer: AnyObject {
    var place: RowPlace { get }
}

struct PlacedRows<Content: View>: View {
    let place: RowPlace
    @ViewBuilder let content: () -> Content
    @StateObject private var position = Held(ScrollPosition(edge: .top))
    @StateObject private var nudge = Local(0)
    @StateObject private var shift = ScrollShift()

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                content()
                    .coordinateSpace(.named(RowPlace.space))
                    .storyMark(StoryID.Editor.rows)
                    .background(alignment: .topLeading) {
                        ScrollShift.Finder(shift).frame(width: Stroke.hairline, height: Stroke.hairline)
                    }
            }
            .scrollPosition(binding)
            .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y + $0.contentInsets.top } action: { _, new in
                place.offset = new
            }
            .onAppear {
                let (position, nudge) = (position, nudge)
                place.scroll = { y in
                    position.value.scrollTo(y: y)
                    nudge.value &+= 1
                }
                shift.pinches = true
                shift.onZoomBegin = { [place] _ in
                    var instant = Transaction()
                    instant.disablesAnimations = true
                    withTransaction(instant) {
                        position.value.scrollTo(y: place.offset)
                        nudge.value &+= 1
                    }
                }
                shift.onZoomEnd = { _ in position.value = ScrollPosition() }
                guard let left = place.left else { return }
                place.pending = (left.row, left.into, false)
                DispatchQueue.main.async {
                    guard place.pending?.sought == false else { return }
                    place.pending?.sought = true
                    proxy.scrollTo(left.row, anchor: .top)
                }
            }
            .onDisappear {
                shift.onZoomBegin = nil
                shift.onZoomEnd = nil
                place.left = place.current
                place.pending = nil
                place.tops = [:]
                place.offset = 0
            }
        }
    }

    private var binding: Binding<ScrollPosition> {
        _ = nudge.value
        return Binding(get: { position.value }, set: { position.value = $0 })
    }
}

extension View {
    func placedRow(_ row: Int, in place: RowPlace) -> some View {
        id(row).onGeometryChange(for: CGFloat.self) { $0.frame(in: .named(RowPlace.space)).minY } action: { top in
            place.reported(row, top: top)
        }
    }
}
