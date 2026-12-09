import Foundation
import HostClient
import src

@MainActor
package enum ChatPasteStory {
    package static func use(_ root: URL) {
        var env = ProcessInfo.processInfo.environment
        env["CODEX_HOME"] = root.appendingPathComponent("codex-home", isDirectory: true).path
        env["HOME"] = root.appendingPathComponent("home", isDirectory: true).path
        if env["CLAUDE_CONFIG_DIR"] == nil { env["CLAUDE_CONFIG_DIR"] = root.appendingPathComponent("claude", isDirectory: true).path }
        ChatPasting.copies = {
            ChatCopies(env: env, staging: root.appendingPathComponent("copies", isDirectory: true), trash: root.appendingPathComponent("trash", isDirectory: true))
        }
        ChatCopyMarks.shared.url = root.appendingPathComponent("chat-copies.json")
    }

    package static func showBarAtOnce() {
        TransferProgress.shared.showAfter = .zero
        TransferProgress.shared.doneHold = .seconds(6)
    }

    package static func noSSH() { ChatMoving.engine = { _ in nil } }

    package static func reset() {
        TransferProgress.shared.showAfter = defaults.showAfter
        TransferProgress.shared.doneHold = defaults.doneHold
        ChatPasting.copies = defaults.copies
        ChatMoving.engine = defaults.engine
        ChatCopyMarks.shared.url = defaults.marks
        ChatClipboard.shared.clear()
    }

    private static let defaults = (copies: ChatPasting.copies, engine: ChatMoving.engine, marks: ChatCopyMarks.shared.url, showAfter: TransferProgress.shared.showAfter, doneHold: TransferProgress.shared.doneHold)

    package static var held: (id: String, cut: Bool)? { ChatClipboard.shared.clip.map { ($0.id, $0.cut) } }

    package static func clear() { ChatClipboard.shared.clear() }

    package static func ask(in workspace: Workspace) -> String? { workspace.chatPaste?.ask }

    package static func transfers(in workspace: Workspace) -> [(title: String, failure: String?)] {
        TransferProgress.shared.items.filter { $0.window == workspace.transferKey }.map { item in
            if case .failed(let line) = item.state { return (item.title, line) }
            return (item.title, nil)
        }
    }

    package static func bar(in workspace: Workspace) -> [String] {
        TransferProgress.shared.shown(under: nil, window: workspace.transferKey).map { TransferProgress.head($0) }
    }

    package static func dismissBar(in workspace: Workspace) {
        for item in TransferProgress.shared.shown(under: nil, window: workspace.transferKey) { TransferProgress.shared.dismiss(item.id) }
    }

    package static func landedOnBox(alias: String, folder: String, chatId: String, after: ChatTab?) {
        ChatMoving.returned(alias: alias, boxFolder: folder, chatId: chatId, after: after)
    }
}
