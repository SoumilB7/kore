import Foundation
import KoreCore

// "Restore files too" after a rollback: the files the cut turns changed go back as they were
// before the cut message, when the owner asks (never on their own). The backend plans and does
// it with its own copies (`FileHistory`), so a box chat's files are restored on the box. The
// notice says the offer in its words, so a phone shows it as it is; the Mac's row makes its
// last part a button.

extension Chat {
    /// What the rollback notice says: with the offer, its last part is the Mac's button.
    package static func rolledBack(_ offer: FileRestorePlan?) -> String {
        guard let offer, !offer.items.isEmpty else { return rolledBackLine }
        return rolledBackLine + offerSeparator + restoreLabel(offer.items.count)
    }

    package static let rolledBackLine = "Rolled back. Files not changed."
    static let offerSeparator = " · "

    /// "Restore files too · 12 files".
    package static func restoreLabel(_ count: Int) -> String { "Restore files too · \(count) \(count == 1 ? "file" : "files")" }

    /// A rollback notice that carried an offer: its words before the offer.
    package static func offeredRollback(_ text: String) -> Bool { text.hasPrefix(rolledBackLine + offerSeparator + "Restore files too") }

    /// The offer's file count on this notice: only the one it was made with (nil on any other).
    package func restoreOffer(on notice: UUID) -> Int? {
        guard notice == restoreOfferNotice, let offer = restoreOffer else { return nil }
        return offer.items.count
    }

    /// After a rollback: what a restore would put back, kept as the offer when there's any.
    func offerRestore() async -> FileRestorePlan? {
        let plan = await connect().restorePlan()
        restoreOffer = plan?.items.isEmpty == false ? plan : nil
        return restoreOffer
    }

    /// The offer as it stands now (a file may have changed since it was made): the popup lists
    /// this. Nil, and the offer gone, when nothing is left to restore.
    package func refreshRestoreOffer() async -> FileRestorePlan? {
        guard restoreOffer != nil else { return nil }
        let plan = await connect().restorePlan()
        guard restoreOffer != nil else { return nil }
        restoreOffer = plan?.items.isEmpty == false ? plan : nil
        return plan
    }

    /// Restores the offer's files (the owner said so), then says what it did.
    @discardableResult
    package func restoreFiles() async -> FileRestorePlan? {
        guard restoreOffer != nil, !isBusy, !isRollingBack, !closed else { return nil }
        restoreOffer = nil
        guard let done = await connect().restoreFiles() else {
            note("Nothing to restore: the files weren't kept.")
            return nil
        }
        note(Self.restored(done))
        return done
    }

    /// "Restored 3 files. Not restored: a.txt (changed since), …".
    package static func restored(_ done: FileRestorePlan) -> String {
        let count = done.items.count
        var line = count == 0 ? "No files restored." : "Restored \(count) \(count == 1 ? "file" : "files")."
        if !done.skipped.isEmpty {
            let named = done.skipped.prefix(3).map { "\(($0.path as NSString).lastPathComponent) (\(why($0.why)))" }
            let more = done.skipped.count > 3 ? ", and \(done.skipped.count - 3) more" : ""
            line += " Not restored: " + named.joined(separator: ", ") + more + "."
        }
        return line
    }

    /// Why a file stays as it is, in the popup's and the notice's words.
    package static func why(_ skip: FileRestorePlan.Skip) -> String {
        switch skip {
        case .outside: "outside the folder"
        case .changedSince: "changed since"
        case .noCopy: "no copy kept"
        case .failed: "couldn't be written"
        }
    }
}
