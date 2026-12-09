import AppKit
import SwiftUI

@MainActor
package enum StoryHost {
    package static var installed = false { didSet { hosted = installed } }
    package static var firstClicks = false

    package private(set) static var touched: Set<String> = []
    package static func touch(_ what: @autoclosure () -> String) { if installed { touched.insert(what()) } }
    nonisolated(unsafe) private static var hosted = false

    package nonisolated static var board: NSPasteboard.Name { .init(ProcessInfo.processInfo.processName) }

    package nonisolated static var pasteboard: NSPasteboard { hosted ? NSPasteboard(name: board) : .general }

    package static var opened: [URL] = []
    package static var revealed: [URL] = []

    package static func open(_ url: URL) {
        if installed { opened.append(url) } else { NSWorkspace.shared.open(url) }
    }

    package static var pickedFolder: URL?
    package static var pickedSave: URL?
    package static var picks: [String] = []

    package static func claudeSettings(_ real: @autoclosure () -> URL) -> URL? {
        guard installed else { return real() }
        guard let dir = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"], !dir.isEmpty else { return nil }
        return URL(fileURLWithPath: dir, isDirectory: true).appendingPathComponent("settings.json")
    }

    package static func reveal(_ urls: [URL]) {
        if installed { revealed += urls } else { NSWorkspace.shared.activateFileViewerSelecting(urls) }
    }
}

@MainActor
package enum StoryRegistry {
    package typealias Token = Int

    @MainActor
    package final class Entry {
        package let id: String
        package let token: Token
        fileprivate weak var view: NSView?
        fileprivate let rect: (() -> CGRect?)?
        package fileprivate(set) var press: (@MainActor () -> Void)?

        fileprivate init(id: String, token: Token, view: NSView, rect: (() -> CGRect?)?, press: (@MainActor () -> Void)?) {
            self.id = id
            self.token = token
            self.view = view
            self.rect = rect
            self.press = press
        }

        package var window: NSWindow? { view?.window }
        package var registeredView: NSView? { view }

        package var frame: CGRect? {
            guard let view, view.window != nil else { return nil }
            guard let local = rect.map({ $0() }) ?? view.bounds else { return nil }
            return view.convert(local, to: nil)
        }
    }

    private static var entries: [String: [Entry]] = [:]
    private static var next: Token = 0

    package static func entry(_ id: String) -> Entry? {
        entries[id]?.last { $0.window?.isVisible == true }
    }

    package static func entries(_ id: String, in window: NSWindow) -> [Entry] {
        (entries[id] ?? []).filter { $0.window === window }
    }

    package static func entry(_ id: String, in window: NSWindow) -> Entry? {
        entries[id]?.last { $0.window === window }
    }

    package static var ids: [String] {
        entries.compactMap { id, list in list.contains { $0.window?.isVisible == true } ? id : nil }.sorted()
    }

    package static func nearest(to id: String, limit: Int = 8) -> [String] {
        let all = ids
        let segments = id.split(separator: ".")
        func shared(_ other: String) -> Int { zip(segments, other.split(separator: ".")).prefix { $0 == $1 }.count }
        let best = all.map(shared).max() ?? 0
        guard best > 0 else { return [] }
        return Array(all.filter { shared($0) == best }.prefix(limit))
    }

    package static func register(
        _ id: String, in view: NSView, rect: (() -> CGRect?)? = nil, press: (@MainActor () -> Void)? = nil
    ) -> Token {
        next += 1
        entries[id, default: []].append(Entry(id: id, token: next, view: view, rect: rect, press: press))
        return next
    }

    static func unregister(_ token: Token) {
        for (id, list) in entries where list.contains(where: { $0.token == token }) {
            let rest = list.filter { $0.token != token }
            entries[id] = rest.isEmpty ? nil : rest
            return
        }
    }

    private static var wholeViews: [ObjectIdentifier: Token] = [:]

    fileprivate static func registerWhole(_ view: NSView, _ id: String, press: (@MainActor () -> Void)?) {
        if let old = wholeViews[ObjectIdentifier(view)] { unregister(old) }
        wholeViews[ObjectIdentifier(view)] = register(id, in: view, press: press)
    }

    fileprivate static func update(_ token: Token, press: (@MainActor () -> Void)?) {
        for list in entries.values {
            if let entry = list.first(where: { $0.token == token }) { entry.press = press; return }
        }
    }
}

extension NSView {
    @MainActor func registerStory(_ raw: String, press: (@MainActor () -> Void)? = nil) {
        StoryRegistry.registerWhole(self, raw, press: press)
    }
}

struct StoryRegistrar: NSViewRepresentable {
    let id: String
    let press: (@MainActor () -> Void)?

    package init(id: String, press: (@MainActor () -> Void)? = nil) {
        self.id = id
        self.press = press
    }

    package func makeNSView(context: Context) -> NSView { Registrar(id: id, press: press) }

    package func updateNSView(_ nsView: NSView, context: Context) {
        (nsView as? Registrar)?.update(id: id, press: press)
    }

    package static func dismantleNSView(_ nsView: NSView, coordinator: ()) {
        (nsView as? Registrar)?.leave()
    }

    private final class Registrar: NSView {
        private var id: String
        private var press: (@MainActor () -> Void)?
        private var token: StoryRegistry.Token?

        init(id: String, press: (@MainActor () -> Void)?) {
            self.id = id
            self.press = press
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { fatalError() }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window == nil { leave() } else { enter() }
        }

        func update(id: String, press: (@MainActor () -> Void)?) {
            self.press = press
            if id != self.id {
                self.id = id
                leave()
                if window != nil { enter() }
            } else if let token {
                StoryRegistry.update(token, press: press)
            }
        }

        private func enter() {
            guard token == nil else { return }
            token = StoryRegistry.register(id, in: self, press: press)
        }

        func leave() {
            if let token { StoryRegistry.unregister(token) }
            token = nil
        }
    }
}
