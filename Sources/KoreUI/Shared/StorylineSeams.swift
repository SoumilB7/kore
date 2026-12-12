import Foundation
import HostClient
import KoreCore
import src

@MainActor
package enum StorylineSeams {
    package static var backend: ((_ provider: String, BackendOptions) -> any ChatBackend)?
    package static var asksFolderTrust: Bool?
    package static var events: ((Chat, ChatEvent) -> Void)?
    package static var accounts: ((_ provider: String) -> AccountCalls?)?
    package static var accountStore: ((_ provider: String) -> AccountStore?)?
    package static var loginUsage: ((_ provider: String, _ login: String?) async throws -> PlanReading)?
    package static var opened: ((URL) -> Void)?
    package static var confirm: ((String) -> Bool)?
    package static var chooseFile: (() -> URL?)?
    package static var sessions: ((_ provider: String, _ folder: URL) -> (own: Bool, extra: [SessionSummary]))?
    package static var historyFile: ((_ provider: String, _ id: String) -> URL?)?
    package static var setArchived: ((_ provider: String, _ id: String, _ archived: Bool) -> Void)?
    package static var sessionFiles: ((_ provider: String, _ id: String) -> [URL])?
    package static var deleteSession: ((_ provider: String, _ id: String) -> String?)?
    package static var sshHosts: (() -> Bool)?
    package static var carryReach: (String) -> (connection: HostConnection, box: CarryBox) {
        get { FileCarries.shared.reach }
        set { FileCarries.shared.reach = newValue }
    }
}
