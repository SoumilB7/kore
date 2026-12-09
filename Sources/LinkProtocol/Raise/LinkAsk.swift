import Foundation

/// What a device that may **ask** (a phone, phase 18 §1 "Abilities") does over the link, on the Mac
/// and on a box alike: follow and read; send within the chat's mode, answer cards plainly, stop,
/// keep drafts, rename, arrange chats, tabs and windows Kore already has, and ask the Mac to copy a
/// chat into a window it has (the Mac runs the copy). Every card's Allow is a
/// plain tap (owner, 2026-11-20). Never accounts or sign-ins, a box's files, Always allow, or a
/// raise without the fingerprint: a mode or an Arsenal tier takes a signed `raise`
/// (`LinkRaiseWire`). Of accounts, only
/// their usage is read (1.14 `account.usage` without a login): no login named, nothing switched.
package enum LinkAsk {
    /// The 1.2 control commands ask covers.
    package static func allows(_ kind: ControlKind) -> Bool {
        switch kind {
        case .chatRename, .chatClose, .chatSelect, .chatSetModel, .chatSetEffort, .chatSetFast, .chatCompact, .chatSetAutoCompact, .chatFork,
            .chatRetry, .chatContinue, .chatSendAtReset, .chatCancelContinue, .chatNew, .chatSetDraft, .tabMove, .tabReopen, .groupSet, .groupEdit,
            .groupUngroup, .groupClose, .boardNew, .boardAttach, .boardDetach, .boardSection, .boardClose, .windowOpen, .windowReopen, .windowClose, .historyOpen,
            .historyRename, .historyArchive, .macStayAwake, .chatSetArsenal, .arsenalStopAll,
            // Cap "copyVia": a copy the Mac runs with its own grants (owner, 2026-11-24); a box refuses it.
            .chatCopyVia,
            // S6: a box chat's reminder, a dot only (D9); what a viewer saw (F30).
            .chatReminder, .attnAck:
            true
        case .chatRollback, .windowShown, .accountSignIn, .accountSubmit, .accountCancel, .accountSwitch, .accountRemove, .accountSignOut,
            .accountRefresh, .accountPrivacy, .accountList, .accountUsage, .chatSetPlanAllow, .arsenalSwitch, .foldersList, .folderAdd, .folderTrust,
            .authGh, .syncWatch, .syncUnwatch, .syncTree, .layoutImport, .layoutRollback, .fsList, .fsRead, .fsMkdir, .fsWrite, .fsCreate, .fsRename, .fsDelete, .fsSearch, .fsWatch,
            .fsCopy, .fsCount, .fsCancel, .chatRelease, .chatAdopt, .chatMirror, .syncFlush, .chatCopy, .chatAdoptCopy, .syncApply, .fsStat, .fsFind,
            .fsUsage, .fsWork, .accountImport, .accountExport, .accountFingerprints, .pipeOpen, .pipeExpect, .pipeSend:
            false
        }
    }

    /// Arsenal's tiers from lowest ("off") up: a move up is a raise.
    static func arsenalRaises(from current: String?, to tier: String) -> Bool {
        let order = ["off"] + LinkPolicy.arsenalTiers
        guard let to = order.firstIndex(of: tier) else { return true }
        return to > (order.firstIndex(of: current ?? "off") ?? 0)
    }

    /// A control command as ask may send it: allowed kinds only, checked as full control checks
    /// them, and an Arsenal tier raised only with the fingerprint.
    package static func check(_ kind: ControlKind, _ args: ControlArgs, _ chat: LinkPolicy.ChatFacts?, arsenal: String?) -> LinkPolicy.Verdict {
        if kind == .accountUsage {
            // A read of the CLI's logins' usage, pushed back in `clis[].usage`; one login's own
            // reading is the Mac's.
            guard args.login == nil else { return .deny(.deniedControl, "A phone can't do that; do it in Kore.") }
            return LinkPolicy.check(kind, args, chat, control: .full)
        }
        guard allows(kind) else { return .deny(.deniedControl, "A phone can't do that; do it in Kore.") }
        if kind == .chatSetArsenal, arsenalRaises(from: arsenal, to: args.tier ?? "") {
            return .deny(.raiseMode, "Raising Arsenal takes your fingerprint.")
        }
        return LinkPolicy.check(kind, args, chat, control: .full)
    }
}
