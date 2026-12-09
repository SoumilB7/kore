import AppKit
import src

@MainActor
package enum AttachPanel {
    package struct Open {
        package let panel: NSOpenPanel
        package weak var window: NSWindow?
        package weak var chat: Chat?
    }

    package private(set) static var open: Open?
    private static var kept: NSOpenPanel?
    private static var observer: NSObjectProtocol?
    private static var next: (() -> Void)?
    private static var picked: [URL]?

    static func install() {
        guard observer == nil else { return }
        observer = NotificationCenter.default.addObserver(
            forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
        ) { _ in
            MainActor.assumeIsolated {
                if let observer { NotificationCenter.default.removeObserver(observer) }
                warm()
            }
        }
    }

    static func warm() {
        guard kept == nil else { return }
        let start = ContinuousClock.now
        kept = NSOpenPanel()
        UILog.event("attach-panel-warm", ["ms": ms(since: start)])
    }

    static func choose(for chat: Chat, over window: NSWindow?, done: @escaping @MainActor ([URL]) -> Void) {
        if let open {
            if open.panel.isVisible || open.panel.sheetParent != nil {
                if open.window !== window || window == nil {
                    next = { choose(for: chat, over: window, done: done) }
                    open.panel.cancel(nil)
                }
                return
            }
            self.open = nil
        }
        let start = ContinuousClock.now
        let wasKept = kept != nil
        let panel = kept ?? NSOpenPanel()
        kept = panel
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.directoryURL = chat.folder
        let host = window ?? NSApp.keyWindow
        open = Open(panel: panel, window: host, chat: chat)
        let finish: (NSApplication.ModalResponse) -> Void = { response in
            MainActor.assumeIsolated {
                let urls = picked ?? (response == .OK ? panel.urls : [])
                picked = nil
                open = nil
                if let next {
                    self.next = nil
                    DispatchQueue.main.async { MainActor.assumeIsolated { next() } }
                    return
                }
                done(urls)
            }
        }
        if let host { panel.beginSheetModal(for: host, completionHandler: finish) } else { panel.begin(completionHandler: finish) }
        UILog.event("attach-panel", ["ms": ms(since: start), "kept": wasKept ? "1" : "0", "sheet": host == nil ? "0" : "1"])
    }

    package static func storyPick(_ urls: [URL]) {
        guard let open else { return }
        picked = urls
        open.panel.cancel(nil)
    }

    private static func ms(since start: ContinuousClock.Instant) -> String {
        let elapsed = ContinuousClock.now - start
        return String(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000)
    }
}
