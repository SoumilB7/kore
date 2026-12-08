import Foundation

/// 0.3.14 (D1): a box folder's window shown on a Mac is that Mac's, as a Mac's own window is.
/// The Mac says the tab it shows (`window.shown`); the box's window lists it as its active tab and
/// names the Mac (`LinkWindow.shownOn`); a phone's `chat.select` in that window is pushed to that
/// Mac as `Select`, which brings the tab forward there, as it does in a Mac's own window. Viewing
/// a chat on the phone moves nothing on the Mac.
package enum WindowShown {
    /// A box's welcome: it takes `window.shown` and pushes `window.select`.
    package static let cap = "window-shown"

    /// Pushed by the box to the Mac showing the window: show this chat's tab.
    package struct Select: Codable, Sendable, Equatable {
        package static let type = "window.select"
        package var t = Select.type
        package var windowId: String
        package var chatId: String

        package init(windowId: String, chatId: String) {
            self.windowId = windowId
            self.chatId = chatId
        }
    }

    /// What a box says when no Mac shows the window.
    package static let noMac = "No Mac is showing this window now."
}
