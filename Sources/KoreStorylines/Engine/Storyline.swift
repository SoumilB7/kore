import Foundation

@MainActor
package class Storyline: NSObject {
    package class var tags: Set<Tag> { [] }
    package class var needs: Needs { Needs() }
    package class var variants: [Variant] { [.only] }
    class var isFamily: Bool { false }

    class var seesOcclusion: Bool { tags.contains(.energy) }

    package internal(set) var variant: Variant = .only

    nonisolated package required override init() { super.init() }

    package func steps() -> [any Step] { [] }

    class var storyName: String { String(describing: self) }
}

package struct Tag: Hashable, Sendable, ExpressibleByStringLiteral, CustomStringConvertible {
    package let name: String
    package init(_ name: String) { self.name = name }
    package init(stringLiteral value: String) { name = value }
    package var description: String { name }

    package static let gate: Tag = "gate"
    package static let chat: Tag = "chat"
    package static let resume: Tag = "resume"
    package static let claude: Tag = "claude"
    package static let codex: Tag = "codex"
    package static let fork: Tag = "fork"
    package static let editor: Tag = "editor"
    package static let explorer: Tag = "explorer"
    package static let files: Tag = "files"
    package static let agents: Tag = "agents"
    package static let approvals: Tag = "approvals"
    package static let live: Tag = "live"
    static let realInput: Tag = "realinput"
}

package struct Variant: Hashable, Sendable, CustomStringConvertible {
    package let name: String
    package let provider: String?

    package static let only = Variant(name: "", provider: nil)
    package static let claude = Variant(name: "claude", provider: "claude")
    package static let codex = Variant(name: "codex", provider: "codex")

    package var description: String { name }
}

package struct Needs: Sendable {
    package enum Folder: Sendable {
        case empty
        case replay(String)
    }

    package enum CLI: Sendable {
        case run
        case real
    }

    package var folder: Folder = .empty
    package var cli: CLI = .run
    package var window = CGSize(width: 1000, height: 760)

    package init(folder: Folder = .empty, cli: CLI = .run, window: CGSize = CGSize(width: 1000, height: 760)) {
        self.folder = folder
        self.cli = cli
        self.window = window
    }
}
