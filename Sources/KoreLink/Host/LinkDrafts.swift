import Foundation
import KoreUI
import src

@MainActor
final class LinkDrafts {
    static var settle: TimeInterval = 0.5

    private var kept: [String: (text: String, files: [DraftFile], rev: Int)] = [:]
    private var waiting: [String: Chat] = [:]
    private var timer: Timer?
    var changed: ((String) -> Void)?

    func kept(_ chat: Chat, id: String) -> (text: String, files: [DraftFile], rev: Int?) {
        if let made = kept[id] { return (made.text, made.files, made.rev) }
        return (chat.linkDraft, DraftPictures.files(chat.attachments), nil)
    }

    func typed(_ chat: Chat) {
        waiting[chat.id.uuidString] = chat
        timer?.invalidate()
        let timer = Timer(timeInterval: Self.settle, repeats: false) { _ in MainActor.assumeIsolated { [weak self] in self?.keep() } }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func keep() {
        timer?.invalidate()
        timer = nil
        let now = waiting
        waiting = [:]
        for (id, chat) in now {
            let text = chat.linkDraft
            let files = DraftPictures.files(chat.attachments)
            if let had = kept[id], had.text == text, had.files == files { continue }
            kept[id] = (text, files, (kept[id]?.rev ?? 0) + 1)
            changed?(id)
        }
    }

    func reset() {
        timer?.invalidate()
        timer = nil
        kept = [:]
        waiting = [:]
    }
}
