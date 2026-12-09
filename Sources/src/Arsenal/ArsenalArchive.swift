import Foundation

extension Chat {
    package static let archiveAtEndLine = "This chat is archived once this turn ends (not if anything in it would be lost then)."
    package static let archiveNothingLine = "It has no conversation yet, so History has nothing to archive: kore_close closes it."
    package static func archivedLine(_ title: String, short: String) -> String {
        "Archived \u{201C}\(title)\u{201D}. kore archive --undo \(short) puts it back in History."
    }

    @MainActor package static var arsenalArchiveSelf: ((Chat) -> Void)?

    func arsenalArchiveDone(_ event: ChatEvent) {
        guard arsenalArchiveAtEnd, !ChatEngine.isReplay(event), case .turnFinished = event, queuedCount == 0 else { return }
        arsenalArchiveAtEnd = false
        Task { @MainActor [weak self] in
            guard let self, !self.closed else { return }
            Self.arsenalArchiveSelf?(self)
        }
    }

    package func arsenalKeepArchived(_ id: String) {
        arsenalArchived.removeAll { $0 == id }
        arsenalArchived.append(id)
        if arsenalArchived.count > 200 { arsenalArchived.removeFirst(arsenalArchived.count - 200) }
    }
}
