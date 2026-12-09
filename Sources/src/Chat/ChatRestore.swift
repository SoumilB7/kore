import Foundation
import KoreCore

extension Chat {
    package static func rolledBack(_ offer: FileRestorePlan?) -> String {
        guard let offer, !offer.items.isEmpty else { return rolledBackLine }
        return rolledBackLine + offerSeparator + restoreLabel(offer.items.count)
    }

    package static let rolledBackLine = "Rolled back. Files not changed."
    static let offerSeparator = " · "

    package static func restoreLabel(_ count: Int) -> String { "Restore files too · \(count) \(count == 1 ? "file" : "files")" }

    package static func offeredRollback(_ text: String) -> Bool { text.hasPrefix(rolledBackLine + offerSeparator + "Restore files too") }

    package func restoreOffer(on notice: UUID) -> Int? {
        guard notice == restoreOfferNotice, let offer = restoreOffer else { return nil }
        return offer.items.count
    }

    func offerRestore() async -> FileRestorePlan? {
        let plan = await connect().restorePlan()
        restoreOffer = plan?.items.isEmpty == false ? plan : nil
        return restoreOffer
    }

    package func refreshRestoreOffer() async -> FileRestorePlan? {
        guard restoreOffer != nil else { return nil }
        let plan = await connect().restorePlan()
        guard restoreOffer != nil else { return nil }
        restoreOffer = plan?.items.isEmpty == false ? plan : nil
        return plan
    }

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

    package static func why(_ skip: FileRestorePlan.Skip) -> String {
        switch skip {
        case .outside: "outside the folder"
        case .changedSince: "changed since"
        case .noCopy: "no copy kept"
        case .failed: "couldn't be written"
        }
    }
}
