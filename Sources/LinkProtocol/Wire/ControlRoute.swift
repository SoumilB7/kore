package enum ControlRoute: Sendable, Equatable {
    case chat(ChatControl)
    case window(WindowControl)
    case history(HistoryControl)
    case account(AccountControl)
    case login(LoginControl)
    case files(FileControl)
    case pipe(PipeControl)
    case move(MoveControl)
    case sync(SyncControl)
    case folders(FolderControl)
    case arsenalStopAll
    case arsenalSwitch
    case macStayAwake
    case authGh
    case chatCopyVia
    case layout(LayoutControl)
}

extension ControlKind {
    package var route: ControlRoute {
        switch self {
        case .chatRename: .chat(.chatRename)
        case .chatClose: .chat(.chatClose)
        case .chatSelect: .chat(.chatSelect)
        case .chatSetModel: .chat(.chatSetModel)
        case .chatSetEffort: .chat(.chatSetEffort)
        case .chatSetFast: .chat(.chatSetFast)
        case .chatCompact: .chat(.chatCompact)
        case .chatSetAutoCompact: .chat(.chatSetAutoCompact)
        case .chatFork: .chat(.chatFork)
        case .chatRollback: .chat(.chatRollback)
        case .chatRetry: .chat(.chatRetry)
        case .chatContinue: .chat(.chatContinue)
        case .chatSendAtReset: .chat(.chatSendAtReset)
        case .chatCancelContinue: .chat(.chatCancelContinue)
        case .chatSetDraft: .chat(.chatSetDraft)
        case .chatSetArsenal: .chat(.chatSetArsenal)
        case .chatSetPlanAllow: .chat(.chatSetPlanAllow)
        case .chatNew: .window(.chatNew)
        case .tabMove: .window(.tabMove)
        case .tabReopen: .window(.tabReopen)
        case .groupSet: .window(.groupSet)
        case .groupEdit: .window(.groupEdit)
        case .groupUngroup: .window(.groupUngroup)
        case .groupClose: .window(.groupClose)
        case .boardNew: .window(.boardNew)
        case .boardAttach: .window(.boardAttach)
        case .boardDetach: .window(.boardDetach)
        case .boardSection: .window(.boardSection)
        case .boardClose: .window(.boardClose)
        case .windowOpen: .window(.windowOpen)
        case .windowReopen: .window(.windowReopen)
        case .windowClose: .window(.windowClose)
        case .windowShown: .window(.windowShown)
        case .historyOpen: .history(.historyOpen)
        case .historyRename: .history(.historyRename)
        case .historyArchive: .history(.historyArchive)
        case .accountSignIn: .account(.accountSignIn)
        case .accountSubmit: .account(.accountSubmit)
        case .accountCancel: .account(.accountCancel)
        case .accountSwitch: .account(.accountSwitch)
        case .accountRemove: .account(.accountRemove)
        case .accountSignOut: .account(.accountSignOut)
        case .accountRefresh: .account(.accountRefresh)
        case .accountPrivacy: .account(.accountPrivacy)
        case .accountList: .account(.accountList)
        case .accountUsage: .account(.accountUsage)
        case .accountImport: .login(.accountImport)
        case .accountExport: .login(.accountExport)
        case .accountFingerprints: .login(.accountFingerprints)
        case .fsList: .files(.fsList)
        case .fsRead: .files(.fsRead)
        case .fsMkdir: .files(.fsMkdir)
        case .fsWrite: .files(.fsWrite)
        case .fsCreate: .files(.fsCreate)
        case .fsRename: .files(.fsRename)
        case .fsDelete: .files(.fsDelete)
        case .fsSearch: .files(.fsSearch)
        case .fsWatch: .files(.fsWatch)
        case .fsCopy: .files(.fsCopy)
        case .fsCount: .files(.fsCount)
        case .fsCancel: .files(.fsCancel)
        case .fsStat: .files(.fsStat)
        case .fsFind: .files(.fsFind)
        case .fsUsage: .files(.fsUsage)
        case .fsWork: .files(.fsWork)
        case .syncApply: .files(.syncApply)
        case .pipeOpen: .pipe(.pipeOpen)
        case .pipeExpect: .pipe(.pipeExpect)
        case .pipeSend: .pipe(.pipeSend)
        case .chatRelease: .move(.chatRelease)
        case .chatAdopt: .move(.chatAdopt)
        case .chatMirror: .move(.chatMirror)
        case .syncFlush: .move(.syncFlush)
        case .chatCopy: .move(.chatCopy)
        case .chatAdoptCopy: .move(.chatAdoptCopy)
        case .syncWatch: .sync(.syncWatch)
        case .syncUnwatch: .sync(.syncUnwatch)
        case .syncTree: .sync(.syncTree)
        case .foldersList: .folders(.foldersList)
        case .folderAdd: .folders(.folderAdd)
        case .folderTrust: .folders(.folderTrust)
        case .arsenalStopAll: .arsenalStopAll
        case .arsenalSwitch: .arsenalSwitch
        case .macStayAwake: .macStayAwake
        case .authGh: .authGh
        case .chatCopyVia: .chatCopyVia
        case .layoutImport: .layout(.layoutImport)
        case .layoutRollback: .layout(.layoutRollback)
        case .chatReminder: .layout(.chatReminder)
        case .attnAck: .layout(.attnAck)
        }
    }
}

package enum ChatControl: Sendable, Equatable, CaseIterable {
    case chatRename, chatClose, chatSelect, chatSetModel, chatSetEffort, chatSetFast, chatCompact, chatSetAutoCompact, chatFork, chatRollback, chatRetry, chatContinue, chatSendAtReset, chatCancelContinue, chatSetDraft, chatSetArsenal, chatSetPlanAllow
}

package enum WindowControl: Sendable, Equatable, CaseIterable {
    case chatNew, tabMove, tabReopen, groupSet, groupEdit, groupUngroup, groupClose, boardNew, boardAttach, boardDetach, boardSection, boardClose, windowOpen, windowReopen, windowClose, windowShown
}

package enum HistoryControl: Sendable, Equatable, CaseIterable {
    case historyOpen, historyRename, historyArchive
}

package enum AccountControl: Sendable, Equatable, CaseIterable {
    case accountSignIn, accountSubmit, accountCancel, accountSwitch, accountRemove, accountSignOut, accountRefresh, accountPrivacy, accountList, accountUsage
}

package enum LoginControl: Sendable, Equatable, CaseIterable {
    case accountImport, accountExport, accountFingerprints
}

package enum FileControl: Sendable, Equatable, CaseIterable {
    case fsList, fsRead, fsMkdir, fsWrite, fsCreate, fsRename, fsDelete, fsSearch, fsWatch, fsCopy, fsCount, fsCancel, fsStat, fsFind, fsUsage, fsWork, syncApply
}

/// 0.3.14 (S6): who lays out a box's windows, and what moved to the box with it.
package enum LayoutControl: Sendable, Equatable, CaseIterable {
    case layoutImport, layoutRollback, chatReminder, attnAck
}

package enum PipeControl: Sendable, Equatable, CaseIterable {
    case pipeOpen, pipeExpect, pipeSend
}

package enum MoveControl: Sendable, Equatable, CaseIterable {
    case chatRelease, chatAdopt, chatMirror, syncFlush, chatCopy, chatAdoptCopy
}

package enum SyncControl: Sendable, Equatable, CaseIterable {
    case syncWatch, syncUnwatch, syncTree
}

package enum FolderControl: Sendable, Equatable, CaseIterable {
    case foldersList, folderAdd, folderTrust
}
