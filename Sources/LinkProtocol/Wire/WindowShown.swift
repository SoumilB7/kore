import Foundation

package enum WindowShown {
    package static let cap = "window-shown"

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

    package static let noMac = "No Mac is showing this window now."
}
