import AppKit

// AppKit runs local event monitors in no fixed order.
@MainActor
enum WindowEvents {
    static func monitor(_ mask: NSEvent.EventTypeMask, _ handler: @escaping @MainActor (NSEvent) -> NSEvent?) -> Any? {
        NSEvent.addLocalMonitorForEvents(matching: mask) { event in
            if event.type == .keyDown, let window = event.window, KoreAsk.shared.holds(window) { return event }
            return handler(event)
        }
    }
}
