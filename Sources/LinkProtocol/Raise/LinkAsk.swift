import Foundation

package enum LinkAsk {
    package static func allows(_ kind: ControlKind) -> Bool {
        switch kind {
        case .chatRename, .chatClose, .chatSelect, .chatSetModel, .chatSetEffort, .chatSetFast, .chatCompact, .chatSetAutoCompact, .chatFork,
            .chatRetry, .chatContinue, .chatSendAtReset, .chatCancelContinue, .chatNew, .chatSetDraft, .tabMove, .tabReopen, .groupSet, .groupEdit,
            .groupUngroup, .groupClose, .boardNew, .boardAttach, .boardDetach, .boardSection, .boardClose, .windowOpen, .windowReopen, .windowClose, .historyOpen,
            .historyRename, .historyArchive, .macStayAwake, .chatSetArsenal, .arsenalStopAll,
            .chatCopyVia,
            .chatReminder, .attnAck:
            true
        case .chatRollback, .windowShown, .accountSignIn, .accountSubmit, .accountCancel, .accountSwitch, .accountRemove, .accountSignOut,
            .accountRefresh, .accountPrivacy, .accountList, .accountUsage, .chatSetPlanAllow, .arsenalSwitch, .foldersList, .folderAdd, .folderTrust,
            .authGh, .syncWatch, .syncUnwatch, .syncTree, .layoutImport, .layoutRollback, .fsList, .fsRead, .fsMkdir, .fsWrite, .fsCreate, .fsRename, .fsDelete, .fsSearch, .fsWatch,
            .fsCopy, .fsCount, .fsCancel, .chatRelease, .chatAdopt, .chatMirror, .syncFlush, .chatCopy, .chatAdoptCopy, .windowSide, .syncApply, .fsStat, .fsFind,
            .fsUsage, .fsWork, .accountImport, .accountExport, .accountFingerprints, .pipeOpen, .pipeExpect, .pipeSend:
            false
        }
    }

    static func arsenalRaises(from current: String?, to tier: String) -> Bool {
        let order = ["off"] + LinkPolicy.arsenalTiers
        guard let to = order.firstIndex(of: tier) else { return true }
        return to > (order.firstIndex(of: current ?? "off") ?? 0)
    }

    package static func check(_ kind: ControlKind, _ args: ControlArgs, _ chat: LinkPolicy.ChatFacts?, arsenal: String?) -> LinkPolicy.Verdict {
        if kind == .accountUsage {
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
