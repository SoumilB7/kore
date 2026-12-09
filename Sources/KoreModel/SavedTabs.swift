import Foundation
import src

package struct SavedTabs: Codable, Equatable {
    package struct Tab: Codable, Equatable {
        package var provider: String?
        package var session: String?
        package var title: String?
        package var file: String?
        package var draft: ChatDraft? = nil
        package var board: SavedBoard? = nil
        package var group: UUID? = nil
        package var settingsAt: Date? = nil
        package var working: SavedWork? = nil
        package var reminder: ChatReminder? = nil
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

    package static let closedLimit = 20
    package static let draftLimit = 100

    package static func draftKey(_ provider: String, _ session: String) -> String { provider + ":" + session }

    package static func trim(_ drafts: inout [String: ChatDraft], protected: Set<String>) {
        guard drafts.count > draftLimit else { return }
        for key in drafts.keys.sorted() where drafts.count > max(draftLimit, protected.count) && !protected.contains(key) {
            drafts[key] = nil
        }
    }

    private static let key = "openTabs"

    package static func load(for folder: URL) -> SavedTabs? {
        FolderKeys.stored(key, folder).flatMap { try? JSONDecoder().decode(SavedTabs.self, from: $0) }
    }

    package static func store(_ saved: SavedTabs, for folder: URL) {
        UserDefaults.standard.set(try? JSONEncoder().encode(saved), forKey: FolderKeys.key(key, folder))
    }

    package static func key(for folder: URL) -> String { FolderKeys.key(key, folder) }
}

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

package struct SavedBoard: Codable, Equatable {
    package var history: BoardHistory
    package var chats: [String: SavedTabs.Tab]

    package init(history: BoardHistory, chats: [String: SavedTabs.Tab]) {
        self.history = history
        self.chats = chats
    }
}

package enum FolderKeys {
    package static func key(_ base: String, _ folder: URL) -> String { base + "." + folder.standardizedFileURL.path }

    package static func stored(_ base: String, _ folder: URL) -> Data? {
        let defaults = UserDefaults.standard
        if let data = defaults.data(forKey: key(base, folder)) { return data }
        return defaults.dictionary(forKey: base)?[folder.standardizedFileURL.path] as? Data
    }
}
