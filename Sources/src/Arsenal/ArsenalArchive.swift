import Foundation

/// A chat archived through Arsenal (the owner via Kore-main, 2026-12-01): its own agent's archive
/// of it waits for its turn to end, as nothing is archived while it works.
extension Chat {
    package static let archiveLimitedLine = "Act limited archives only this chat and the tabs it opened; another chat needs Act unlimited."
    package static let archiveOwnerLine = "This chat is the user's: archiving it needs Act unlimited."
    package static let unarchiveLimitedLine = "Act limited puts back only the chats this chat archived; another needs Act unlimited."
    package static let archiveAtEndLine = "This chat is archived once this turn ends (not if anything in it would be lost then)."
    package static let archiveNothingLine = "It has no conversation yet, so History has nothing to archive: kore_close closes it."
    package static func archivedLine(_ title: String, short: String) -> String {
        "Archived \u{201C}\(title)\u{201D}. kore archive --undo \(short) puts it back in History."
    }

    /// Archives a chat whose own agent asked for it, now that its turn ended (Kore's agent channel
    /// on the Mac, kore-host on a box sets it).
    @MainActor package static var arsenalArchiveSelf: ((Chat) -> Void)?

    /// After each event: once its turn ends with nothing left queued, the archive it asked for.
    func arsenalArchiveDone(_ event: ChatEvent) {
        guard arsenalArchiveAtEnd, !ChatEngine.isReplay(event), case .turnFinished = event, queuedCount == 0 else { return }
        arsenalArchiveAtEnd = false
        // After this event has been taken in, not inside it.
        Task { @MainActor [weak self] in
            guard let self, !self.closed else { return }
            Self.arsenalArchiveSelf?(self)
        }
    }

    /// Kept for Act limited's undo: the History ids this chat's agent archived (bounded).
    package func arsenalKeepArchived(_ id: String) {
        arsenalArchived.removeAll { $0 == id }
        arsenalArchived.append(id)
        if arsenalArchived.count > 200 { arsenalArchived.removeFirst(arsenalArchived.count - 200) }
    }
}
