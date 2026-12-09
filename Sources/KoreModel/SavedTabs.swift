import Foundation
import src

/// A folder's open tabs, kept so its window reopens with what was open last time, not every
/// chat. A restored chat starts its CLI only once its tab is shown. (`Workspace.Saved`.)
package struct SavedTabs: Codable, Equatable {
    package struct Tab: Codable, Equatable {
        /// `Provider` raw value; nil for an empty tab.
        package var provider: String?
        /// nil for a chat with nothing in it yet: it comes back as a fresh chat.
        package var session: String?
        package var title: String?
        /// A file tab's path.
        package var file: String?
        package var draft: ChatDraft? = nil
        /// A board tab's layout and chats.
        package var board: SavedBoard? = nil
        /// The tab group it's in.
        package var group: UUID? = nil
        /// When its chat's settings last changed here (`Chat.settingsChangedAt`): a box chat
        /// held here says on its send back whether they changed since it came, after a relaunch too.
        package var settingsAt: Date? = nil
        /// Its chat was working as the window went (`ResumeAfterClose.swift`).
        package var working: SavedWork? = nil
        /// Its chat's reminder (`ChatReminder`), due or not.
        package var reminder: ChatReminder? = nil
        /// The chat whose agent opened it, and in which turn (`ArsenalOpener`).
        package var opener: ArsenalOpener? = nil

        package init(
            provider: String? = nil, session: String? = nil, title: String? = nil, file: String? = nil, draft: ChatDraft? = nil,
            board: SavedBoard? = nil, group: UUID? = nil, settingsAt: Date? = nil, working: SavedWork? = nil,
            reminder: ChatReminder? = nil, opener: ArsenalOpener? = nil
        ) {
            self.provider = provider
            self.session = session
            self.title = title
            self.file = file
            self.draft = draft
            self.board = board
            self.group = group
            self.settingsAt = settingsAt
            self.working = working
            self.reminder = reminder
            self.opener = opener
        }
    }

    package struct Closed: Codable, Equatable {
        package var id = UUID()
        package var tab: Tab
        package var index: Int
        package var agent: String? = nil
        package var parent: UUID? = nil
        /// Closed with others at once: ⇧⌘T reopens the whole batch.
        package var batch: UUID? = nil

        package init(id: UUID = UUID(), tab: Tab, index: Int, agent: String? = nil, parent: UUID? = nil, batch: UUID? = nil) {
            self.id = id
            self.tab = tab
            self.index = index
            self.agent = agent
            self.parent = parent
            self.batch = batch
        }
    }

    package var tabs: [Tab]
    package var active: Int
    package var closed: [Closed]? = nil
    package var drafts: [String: ChatDraft]? = nil
    package var groups: [TabGroup]? = nil
    /// When it was saved, while a chat in it was working: Resume's "Kore closed at".
    package var savedAt: Date? = nil

    package init(
        tabs: [Tab], active: Int, closed: [Closed]? = nil, drafts: [String: ChatDraft]? = nil, groups: [TabGroup]? = nil,
        savedAt: Date? = nil
    ) {
        self.tabs = tabs
        self.active = active
        self.closed = closed
        self.drafts = drafts
        self.groups = groups
        self.savedAt = savedAt
    }

    /// The closed tabs ⇧⌘T can bring back.
    package static let closedLimit = 20
    /// Drafts kept for closed sessions, past those still protected by a tab or a closed tab.
    package static let draftLimit = 100

    /// A session's kept draft's key.
    package static func draftKey(_ provider: String, _ session: String) -> String { provider + ":" + session }

    /// Past `draftLimit`, drafts go (by key order) unless `protected`.
    package static func trim(_ drafts: inout [String: ChatDraft], protected: Set<String>) {
        guard drafts.count > draftLimit else { return }
        for key in drafts.keys.sorted() where drafts.count > max(draftLimit, protected.count) && !protected.contains(key) {
            drafts[key] = nil
        }
    }

    private static let key = "openTabs"

    /// The folder's saved tabs, if any (and readable).
    package static func load(for folder: URL) -> SavedTabs? {
        FolderKeys.stored(key, folder).flatMap { try? JSONDecoder().decode(SavedTabs.self, from: $0) }
    }

    /// Kept as the folder's tabs.
    package static func store(_ saved: SavedTabs, for folder: URL) {
        UserDefaults.standard.set(try? JSONEncoder().encode(saved), forKey: FolderKeys.key(key, folder))
    }

    /// Its key for `folder`, as the folder moves.
    package static func key(for folder: URL) -> String { FolderKeys.key(key, folder) }
}

/// A chat working as its window went: its sub-agents and background commands then (nil: none),
/// whether a turn ran, whether an approval waited on you, and its queued sends.
package struct SavedWork: Codable, Equatable {
    package var agents: Int?
    package var commands: Int?
    package var turn: Bool? = nil
    package var waiting: Bool? = nil
    package var queued: Int? = nil

    package init(agents: Int? = nil, commands: Int? = nil, turn: Bool? = nil, waiting: Bool? = nil, queued: Int? = nil) {
        self.agents = agents
        self.commands = commands
        self.turn = turn
        self.waiting = waiting
        self.queued = queued
    }
}

/// A board as it's saved with the window's tabs: its layout with its undo steps, and each
/// tile's chat as a tab would save it (by session id; no pixel sizes).
package struct SavedBoard: Codable, Equatable {
    package var history: BoardHistory
    /// By tile id.
    package var chats: [String: SavedTabs.Tab]

    package init(history: BoardHistory, chats: [String: SavedTabs.Tab]) {
        self.history = history
        self.chats = chats
    }
}

/// Where a folder's things are kept: one small key per folder ("openTabs./path/to/folder"), not
/// one dictionary of every folder rewritten on each change.
package enum FolderKeys {
    package static func key(_ base: String, _ folder: URL) -> String { base + "." + folder.standardizedFileURL.path }

    /// The folder's own key, else its entry in the dictionary older builds kept.
    package static func stored(_ base: String, _ folder: URL) -> Data? {
        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: key(base, folder)) { return data }
        return defaults.dictionary(forKey: base)?[folder.standardizedFileURL.path] as? Data
    }
}
