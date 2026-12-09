import AppKit

// Window-server-posted events go to the frontmost app; posted keystrokes can reach the user's other apps.
@MainActor
package final class RealInput {
    package let keys: Bool
    package let dry: Bool
    private let countdown: Int
    private var started = false
    private var cursor: CGPoint?
    private var previous: NSRunningApplication?
    private(set) var banner: NSWindow?
    private(set) var posted: [CGEvent] = []

    package init(keys: Bool, dry: Bool = false, countdown: Int = 3) {
        self.keys = keys
        self.dry = dry
        self.countdown = countdown
    }

    func move(to point: CGPoint, in window: NSWindow) async throws {
        try await start(window)
        post(.mouseMoved, at: global(point, in: window))
        try await settle()
    }

    func click(at point: CGPoint, in window: NSWindow, count: Int) async throws {
        try await start(window)
        let at = global(point, in: window)
        post(.mouseMoved, at: at)
        for n in 1...max(count, 1) {
            post(.leftMouseDown, at: at, clickCount: n)
            post(.leftMouseUp, at: at, clickCount: n)
        }
        try await settle()
    }

    func key(_ chord: KeyChord, in window: NSWindow) async throws {
        guard keys else { throw StoryFailure.needsRealInput("posting the key \(chord) (it also needs --real-keys)") }
        try await start(window)
        for down in [true, false] {
            let event = CGEvent(keyboardEventSource: nil, virtualKey: chord.keyCode, keyDown: down)
            event?.flags = chord.cgFlags
            send(event)
        }
        try await settle()
    }

    package func finish() {
        guard started else { return }
        started = false
        if let cursor, !dry { CGWarpMouseCursorPosition(cursor) }
        banner?.orderOut(nil)
        banner = nil
        if let previous, previous != NSRunningApplication.current { previous.activate() }
    }

    private func start(_ window: NSWindow) async throws {
        if started { return }
        started = true
        cursor = CGEvent(source: nil)?.location
        previous = NSWorkspace.shared.frontmostApplication
        let banner = Self.banner(over: window)
        self.banner = banner
        for left in stride(from: countdown, to: 0, by: -1) {
            Self.say("Real input in \(left)…", on: banner)
            try await Task.sleep(for: .seconds(1))
        }
        Self.say("Real input", on: banner)
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
        try await settle()
    }

    private static func banner(over window: NSWindow) -> NSWindow {
        let size = CGSize(width: 220, height: 34)
        let frame = window.frame
        let banner = NSPanel(
            contentRect: CGRect(x: frame.midX - size.width / 2, y: frame.maxY - size.height - 52, width: size.width, height: size.height),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        banner.isOpaque = false
        banner.backgroundColor = .clear
        banner.level = .floating
        banner.ignoresMouseEvents = true
        let pill = NSView(frame: CGRect(origin: .zero, size: size))
        pill.wantsLayer = true
        pill.layer?.backgroundColor = NSColor.systemRed.cgColor
        pill.layer?.cornerRadius = size.height / 2
        let label = NSTextField(labelWithString: "")
        label.font = .systemFont(ofSize: 14, weight: .semibold)
        label.textColor = .white
        label.alignment = .center
        label.translatesAutoresizingMaskIntoConstraints = false
        pill.addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: pill.centerXAnchor),
            label.centerYAnchor.constraint(equalTo: pill.centerYAnchor),
        ])
        banner.contentView = pill
        window.addChildWindow(banner, ordered: .above)
        return banner
    }

    private static func say(_ text: String, on banner: NSWindow) {
        (banner.contentView?.subviews.first as? NSTextField)?.stringValue = text
    }

    private func global(_ point: CGPoint, in window: NSWindow) -> CGPoint {
        let screen = window.convertPoint(toScreen: point)
        let primary = NSScreen.screens.first?.frame.height ?? 0
        return CGPoint(x: screen.x, y: primary - screen.y)
    }

    private func post(_ type: CGEventType, at point: CGPoint, clickCount: Int = 1) {
        let event = CGEvent(mouseEventSource: nil, mouseType: type, mouseCursorPosition: point, mouseButton: .left)
        event?.setIntegerValueField(.mouseEventClickState, value: Int64(clickCount))
        send(event)
    }

    private func send(_ event: CGEvent?) {
        guard let event else { return }
        if dry { posted.append(event) } else { event.post(tap: .cghidEventTap) }
    }

    private func settle() async throws {
        try await Task.sleep(for: .milliseconds(120))
    }
}

extension KeyChord {
    var cgFlags: CGEventFlags {
        var flags: CGEventFlags = []
        if modifiers.contains(.command) { flags.insert(.maskCommand) }
        if modifiers.contains(.shift) { flags.insert(.maskShift) }
        if modifiers.contains(.option) { flags.insert(.maskAlternate) }
        if modifiers.contains(.control) { flags.insert(.maskControl) }
        return flags
    }
}
