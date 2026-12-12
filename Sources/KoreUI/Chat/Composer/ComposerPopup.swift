import AppKit
import src
import SwiftUI

struct ComposerPopup<Content: View>: View {
    let chat: Chat
    let id: StoryID
    var room: CGFloat?
    var edge: HorizontalEdge = .leading
    var hugs = false
    let isOpen: @MainActor () -> Bool
    let stepBack: @MainActor () -> Bool
    let close: @MainActor () -> Void
    var editing: @MainActor () -> Bool = { false }
    var keys: @MainActor (NSEvent) -> Bool = { _ in false }
    var spare: @MainActor () -> CGRect? = { nil }
    var corners: Color = Theme.cornerOption
    @ViewBuilder let content: () -> Content
    @StateObject private var frame = Held(CGRect.zero)
    @StateObject private var window = Held<NSWindow?>(nil)
    @StateObject private var monitor = Held<Any?>(nil)
    @StateObject private var stops = Held(TabStops())

    var body: some View {
        sized
            .tabStops(stops.value)
            .panel(.panel)
            .cornerMarks(corners)
            .frame(maxWidth: Size.usagePopupMax)
            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { frame.value = $0 }
            .background(WindowReader { window.value = $0 })
            .storyID(id)
            .frame(maxWidth: .infinity, alignment: edge == .leading ? .leading : .trailing)
            .onChange(of: chat.draft) { close() }
            .onChange(of: chat.attachments.count) { close() }
            .onAppear {
                monitor.value = WindowEvents.monitor([.leftMouseDown, .rightMouseDown, .keyDown]) { handle($0) }
            }
            .onDisappear {
                if let m = monitor.value { NSEvent.removeMonitor(m) }
                monitor.value = nil
            }
    }

    @ViewBuilder private var sized: some View {
        if let room {
            ScrollView {
                padded
            }
            .scrollIndicators(.automatic)
            .frame(maxHeight: room)
            .fixedSize(horizontal: false, vertical: true)
        } else {
            padded
        }
    }

    @ViewBuilder private var padded: some View {
        if hugs {
            content().padding(Inset.well).fixedSize()
        } else {
            content()
                .padding(Inset.well)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func handle(_ event: NSEvent) -> NSEvent? {
        guard let window = window.value, event.window === window, isOpen() else { return event }
        if event.type == .keyDown, event.keyCode == 53, stepBack() { return nil }
        if event.type == .keyDown, event.keyCode != 53, keys(event) { return nil }
        if event.type == .keyDown, event.keyCode != 53, editing() { return event }
        if event.type == .keyDown {
            if stops.value.handle(event) { return nil }
            close()
            return [53, 36, 76].contains(event.keyCode) ? nil : event
        }
        guard let content = window.contentView else { return event }
        stops.value.clear()
        let point = CGPoint(x: event.locationInWindow.x, y: content.bounds.height - event.locationInWindow.y)
        if !frame.value.contains(point), spare()?.contains(point) != true { close() }
        return event
    }
}
