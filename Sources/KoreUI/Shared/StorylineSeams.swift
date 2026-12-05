import Foundation
import HostClient
import KoreCore
import src

/// Where a storyline host (phase 12's `kore-storylines`, in the `KoreStorylines` target) reaches
/// into the app. Each is nil in Kore itself, so the app runs as it always has.
@MainActor
package enum StorylineSeams {
    /// Makes every chat's backend in place of its provider's (the scripted CLI), from the
    /// provider's id and what the chat would launch with.
    package static var backend: ((_ provider: String, BackendOptions) -> any ChatBackend)?
    /// Whether a new folder's window asks to trust it (`Workspace.asksTrust`); nil: as Kore does.
    package static var asksFolderTrust: Bool?
    /// Every event a chat applies, in order, once its stores have it.
    package static var events: ((Chat, ChatEvent) -> Void)?
    /// Each CLI's login calls (status, sign-in, sign-out) in place of the CLI's own, by
    /// provider id; nil for one left as it is.
    package static var accounts: ((_ provider: String) -> AccountCalls?)?
    /// Account-list plan reads for a login (nil: main), without starting real CLIs.
    /// A chat's Account popup on a scripted box's accounts (`BoxAccountStores` in the app).
    package static var accountStore: ((_ provider: String) -> AccountStore?)?
    package static var loginUsage: ((_ provider: String, _ login: String?) async throws -> PlanReading)?
    /// A sign-in page Kore would have opened in the browser (under a host nothing opens).
    package static var opened: ((URL) -> Void)?
    /// A confirmation Kore would ask in an alert ("trash"), answered by the host instead.
    package static var confirm: ((String) -> Bool)?
    /// The file an open panel would have given (a Vertex key file); nil, none picked.
    package static var chooseFile: (() -> URL?)?
    /// The scripted CLI's chats in a folder's history, by provider id: added to the CLI's own
    /// list, or in place of it (`own` false: a real Codex would read the owner's threads).
    package static var sessions: ((_ provider: String, _ folder: URL) -> (own: Bool, extra: [SessionSummary]))?
    /// A session's history file, by provider id and session id, in place of the CLI's (a scripted
    /// Codex has no `thread/read`); nil, the CLI's own.
    package static var historyFile: ((_ provider: String, _ id: String) -> URL?)?
    /// A chat archived or put back in History, by provider id, in place of the CLI's own (Codex's
    /// is its app server's: a scripted Codex has none).
    package static var setArchived: ((_ provider: String, _ id: String, _ archived: Bool) -> Void)?
    /// An archived chat's own files, and its deletion for good (nil done, else why not), by
    /// provider id, in place of the CLI's (a scripted CLI keeps none in the owner's home).
    package static var sessionFiles: ((_ provider: String, _ id: String) -> [URL])?
    package static var deleteSession: ((_ provider: String, _ id: String) -> String?)?
    /// Whether the SSH config names a host (the Welcome shows its switcher), in place of reading it.
    package static var sshHosts: (() -> Bool)?
    /// The link and SSH a file carry reaches each box by (`FileCarries.reach`): a scripted box's
    /// own, its files in a folder on this Mac.
    package static var carryReach: (String) -> (connection: HostConnection, box: CarryBox) {
        get { FileCarries.shared.reach }
        set { FileCarries.shared.reach = newValue }
    }
}
