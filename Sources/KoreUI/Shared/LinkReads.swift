import Foundation
import KoreModel
import src

extension ChatTab {
    package var agentID: String? { agent }
    package var isFile: Bool { file != nil }
}

package enum ChatAttention: Sendable {
    case waiting, failed, stuck, working, idle
}

extension Chat {
    package var hasStarted: Bool { shown }

    package func startInBackground() async { await startOnce() }

    package var attention: ChatAttention {
        switch BoardTileState.of(self, unseen: false) {
        case .waiting: .waiting
        case .failed: .failed
        case .stuck: .stuck
        case .working: .working
        case .unseen, .idle: .idle
        }
    }
}

extension ControlsStore {
    package var linkCommands: [SlashCommand] { commands.isEmpty ? provider.commands : commands }
}

extension TranscriptStore {
    package func linkAttachments(_ entry: Entry) -> [Attachment] { chips(entry) }
}

extension Attachment {
    package var linkURL: URL? { url }
    package var linkImageData: Data? { imageData }
    package var linkKind: Kind { kind }
}

extension Attachments {
    package static func linkSaveImage(_ data: Data) -> URL? { saveImage(data) }

    package static func linkKind(of url: URL) -> Attachment.Kind { kind(of: url) }

    package static var linkFolder: URL { FileManager.default.temporaryDirectory.appendingPathComponent("Kore", isDirectory: true) }
}
