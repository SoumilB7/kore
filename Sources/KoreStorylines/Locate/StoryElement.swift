import AppKit
import KoreUI

@MainActor
package struct StoryElement {
    package let id: StoryID
    let entry: StoryRegistry.Entry

    package init?(_ id: StoryID) {
        guard let entry = StoryRegistry.entry(id.raw) else { return nil }
        self.id = id
        self.entry = entry
    }

    package init?(_ id: StoryID, in window: NSWindow) {
        guard let entry = StoryRegistry.entry(id.raw, in: window) else { return nil }
        self.id = id
        self.entry = entry
    }

    package var window: NSWindow? { entry.window }
    package var frame: CGRect? { entry.frame }
    var hasPress: Bool { entry.press != nil }
    package var press: (@MainActor () -> Void)? { entry.press }

    package var registeredView: NSView? { entry.registeredView }

    package var view: NSView? {
        guard let window, let frame, let content = window.contentView else { return nil }
        return content.hitTest(CGPoint(x: frame.midX, y: frame.midY))
    }
}
