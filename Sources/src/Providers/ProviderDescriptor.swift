import Foundation
import KoreCore

package struct ProviderDescriptor: Identifiable, Sendable {
    package let id: String
    package let name: String
    package let logoSVG: String
    package let logoIsTemplate: Bool
    package let modes: [ModeOption]
    package let planToggle: ModeOption?
    package let historyAgent: SessionSummary.Agent
    package let availableModes: @Sendable (_ model: ModelOption?) -> [ModeOption]
    let nextMode: @Sendable (_ mode: String, _ planMode: Bool, _ available: [ModeOption]) -> ModeStep
    package let makeBackend: @MainActor @Sendable (BackendOptions) -> any ChatBackend
    package let sessions: @Sendable (_ folder: URL) async -> [SessionSummary]?
    package let setArchived: @Sendable (_ id: String, _ archived: Bool, _ folder: URL) async -> Void
    package let historyFile: @Sendable (_ id: String, _ folder: URL) async -> URL?
    package let usage: UsageWording
    package let account: AccountOps
    package var install = InstallWording(maker: "", source: "")
    package var fastMode = false
    package var commands: [SlashCommand] = []
    package var pastPage: @Sendable (_ id: String, _ folder: URL) async -> PastPage? = { _, _ in nil }
    package var sessionFiles: @Sendable (_ session: SessionSummary, _ folder: URL) -> [URL] = { _, _ in [] }
    package var deleteSession: @Sendable (_ session: SessionSummary, _ folder: URL) async -> String? = { _, _ in "This CLI's chats can't be deleted from Kore." }
}

package struct InstallWording: Sendable {
    package let maker: String
    package let source: String
}

package struct UsageWording: Sendable {
    package let product: String
    package let rows: [String]
    package let resetsCaption: String?
    package var fastCost = FastCost(times: "", detail: "")
    package var limitReset: URL?

    package func limitReset(for identity: AccountIdentity?) -> URL? {
        guard let limitReset else { return nil }
        guard let identity else { return limitReset }
        return identity.platform == nil && identity.plan != "Claude Console" ? limitReset : nil
    }

    package var signedOut: String { "\(product) is signed out." }

    package func failed(_ detail: String?) -> String {
        "Couldn't read limits from \(product)" + (detail.map { ": " + $0 } ?? ".")
    }
}

package struct FastCost: Sendable {
    package let times: String
    package let detail: String
}

package enum ModeStep {
    case mode(String)
    case togglePlan
}

extension ProviderDescriptor: Hashable {
    package static func == (a: Self, b: Self) -> Bool { a.id == b.id }
    package func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

extension ProviderDescriptor {
    package init?(rawValue: String) {
        guard let provider = Registry.provider(rawValue) else { return nil }
        self = provider
    }

    package var rawValue: String { id }

    package static var allCases: [ProviderDescriptor] { Registry.all }
}

package enum Registry {
    package static let all: [ProviderDescriptor] = [.claude, .codex]

    package static func provider(_ id: String) -> ProviderDescriptor? { all.first { $0.id == id } }

    package static func provider(for agent: SessionSummary.Agent) -> ProviderDescriptor {
        all.first { $0.historyAgent == agent } ?? all[0]
    }
}
