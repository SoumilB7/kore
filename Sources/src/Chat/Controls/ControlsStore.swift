import Foundation
import KoreCore
import Observation

/// The chat's mode, model, effort and `/` commands: what the composer bar shows. Model and
/// effort changes are optimistic; `Chat` sends them to the backend.
@MainActor @Observable
package final class ControlsStore {
    package let provider: ProviderDescriptor
    /// The provider's mode id (Claude permission mode / Codex permissions preset).
    package var mode: String
    /// The provider's plan toggle (Codex); Claude's plan is a mode.
    package var planMode = false
    /// "Allow commands in Plan": while planning, Kore answers each permission with allow.
    package var planAllow = false
    package private(set) var models: [ModelOption] = []
    package var modelId: String?
    package var effort: String?
    /// Fast mode: as the CLI last said, or as the user just set it.
    package var fastMode = false
    /// On, at standard speed for now (after a rate limit).
    package private(set) var fastPaused = false
    /// The account can have fast mode, as the CLI last said.
    package private(set) var fastOffered: Bool?
    package private(set) var fastKnown = false
    package private(set) var fastUnavailable: String?
    package var fastChanging = false
    /// The CLI's own remote control of the chat (`/` → Remote control); nil while it's off.
    package private(set) var remote: RemoteControl?
    /// Why the CLI can't offer it at all; nil when it can, or can't say yet.
    package private(set) var remoteUnavailable: String?
    package var remoteChanging = false
    /// The "/" commands as the CLI listed them (kept with a box's chat as they are).
    package private(set) var commands: [SlashCommand] = []
    /// The "/" menu's commands: the CLI's, and Kore's /rename whenever the chat's provider takes
    /// it, whatever the CLI listed (or before it has listed anything).
    package var offered: [SlashCommand] { provider.renames ? SlashCommand.withRename(commands) : commands }
    /// Who changed the mode last, when it was the agent ("Claude", a sub-agent's name); nil
    /// once the user sets it. The pill's help says so.
    package var changedBy: String?
    /// Bumped by each agent change: the pill flashes once.
    package var agentChangeSeq = 0
    private let memory: ModeMemory

    /// Starts in the mode the user last picked, while it's offered; else the provider's first.
    /// `modelsListed`: where each list the CLI gives goes besides the picker (Arsenal's models).
    private let modelsListed: (String, [ModelOption]) -> Void

    package init(provider: ProviderDescriptor, memory: ModeMemory, modelsListed: @escaping (String, [ModelOption]) -> Void = { _, _ in }) {
        self.provider = provider
        self.memory = memory
        self.modelsListed = modelsListed
        let offered = provider.availableModes(nil)
        mode = memory.mode(for: provider).flatMap { id in offered.first { $0.id == id && $0.id != "plan" }?.id } ?? provider.modes[0].id
    }

    /// The user picked `id`: new chats start in it. Plan isn't kept: it's for the task at hand.
    package func remember(_ id: String) {
        guard id != "plan", provider.modes.contains(where: { $0.id == id }) else { return }
        memory.remember(id, for: provider)
    }

    /// The CLI's list read again (`ModelCatalog`): the picker's rows only, the model as it was.
    package func listModels(_ fresh: [ModelOption]) {
        let merged = ModelCatalog.merged(fresh, into: models, current: modelId)
        guard merged != models else { return }
        models = merged
        modelsListed(provider.id, merged)
    }

    /// What a chat came with (a fork's original's, a copy's), shown before its CLI says its own:
    /// the model and effort it starts on, and its CLI's model list as Kore last had it. The CLI's
    /// first report (`.controlsLoaded`) replaces them.
    package func carried(model: String?, effort: String?, models list: [ModelOption]) {
        if models.isEmpty, !list.isEmpty { models = list }
        if let model { modelId = model }
        if let effort { self.effort = effort }
    }

    package func apply(_ event: ChatEvent) {
        switch event {
        case .controlsLoaded(let controls):
            models = controls.models
            modelsListed(provider.id, controls.models)
            modelId = controls.model
            effort = controls.effort
            commands = controls.commands
            // A fresh CLI may belong to another login. Its capability report must not inherit
            // an account blocker (or permission) from the previous process.
            fastKnown = false
            fastOffered = nil
            fastUnavailable = nil
            (fastMode, fastPaused) = (false, false)
        case .modeChanged(let change):
            mode = change.mode
        case .planModeChanged(let change):
            planMode = change.on
        case .fastModeChanged(let report):
            // A model without it reports it off, and the switch is hidden on it: the CLI keeps the
            // setting for the next model that has it.
            fastKnown = true
            guard currentModel?.supportsFastMode != false else { return }
            (fastMode, fastPaused) = (report.on, report.on && report.paused)
            if let offered = report.offered {
                fastOffered = offered
                fastUnavailable = offered ? nil : report.unavailable ?? "Unavailable for this account"
            }
        case .controlsSet(let set):
            if let model = set.model { modelId = model }
            if let effort = set.effort { self.effort = effort }
            if let on = set.planAllow { planAllow = on }
        case .remoteControl(let state):
            remote = state
        case .remoteControlUnavailable(let reason):
            remoteUnavailable = reason
        case .replayed(let events):
            events.forEach(apply)
        default:
            break
        }
    }

    package var availableModes: [ModeOption] {
        let modes = provider.availableModes(currentModel)
        guard let levelCap = cap else { return modes }
        return modes.filter { $0.level <= levelCap }
    }

    /// The most permissive level the picker offers: a box's chat stops at Auto (3), the most a
    /// box takes from a Mac. Nil: every mode.
    @ObservationIgnored package var levelCap: Int?
    /// Why the modes past `levelCap` can't be picked here ("Box chats go up to Auto"): the picker
    /// shows them dim, saying so.
    @ObservationIgnored package var levelCapNote: String?
    /// The most permissive level Arsenal may move this chat to: a box's chat stops at Auto, even
    /// where the person may pick Full access. Nil: Arsenal's own rules only.
    @ObservationIgnored package var arsenalCap: Int?
    /// True while `levelCap` doesn't hold: a box that takes Full access from this Mac.
    @ObservationIgnored package var levelCapLifted: (@MainActor () -> Bool)?
    private var cap: Int? { levelCapLifted?() == true ? nil : levelCap }

    /// The modes this model offers past `levelCap`: shown dim, not picked.
    package var cappedModes: [ModeOption] {
        guard let levelCap = cap else { return [] }
        return provider.availableModes(currentModel).filter { $0.level > levelCap && $0.listed }
    }

    /// The mode is one this model offers (a model without Auto doesn't).
    package var modeOffered: Bool { availableModes.contains { $0.id == mode } }

    package var activeMode: ModeOption {
        if planMode, let plan = provider.planToggle { return plan }
        return permissionsMode
    }

    /// Planning: Claude's Plan mode, or Codex's Plan switch on.
    package var planning: Bool { activeMode.id == "plan" }

    /// Kore answers it with allow itself, no card: a plain permission while planning with the switch on.
    package func autoAllows(_ approval: Approval) -> Bool { planAllow && planning && approval.isPermission }

    /// The chat's own switch, kept under its session id.
    package func restorePlanAllow(chat session: String) { planAllow = memory.planAllow(chat: session) }
    package func keepPlanAllow(chat session: String) { memory.remember(planAllow: planAllow, chat: session) }

    /// The mode apart from a plan toggle.
    package var permissionsMode: ModeOption { provider.modes.first { $0.id == mode } ?? provider.modes[0] }

    package var currentModel: ModelOption? { models.first { $0.id == modelId } }

    /// A supported model and a CLI that reports fast mode. Unknown account availability
    /// allows an explicit opt-in; an actual blocker stays visible with its reason.
    package var fastModeShown: Bool { fastKnown && currentModel?.supportsFastMode == true }
    package var fastModeEnabled: Bool { fastModeShown && (fastMode || fastOffered != false) && !fastChanging }

    package var modelLabel: String { currentModel?.name ?? modelId ?? provider.name }

    /// Nil for a model without efforts: the pill shows the model alone.
    package var effortLabel: String? {
        guard let effort, currentModel?.efforts.isEmpty != true else { return nil }
        return EffortScale.name(effort)
    }

    /// Every level the CLI's models offer, lowest first: the picker's slider.
    package var effortScale: [String] { EffortScale.levels(models) }
}

/// The mode the user last picked for each provider, which new chats start in: one small key
/// per provider ("lastMode.claude"). The agent's own changes aren't picks.
package struct ModeMemory {
    private static let key = "lastMode."
    /// Nil keeps and reads nothing.
    package let defaults: UserDefaults?

    package init(defaults: UserDefaults?) { self.defaults = defaults }

    /// Dev runs (any KORE_ hook) and storylines start where a fresh install does, and leave
    /// the owner's choice alone. A Full access kept by an older Kore is dropped: new chats start
    /// in the provider's first mode again.
    package func mode(for provider: ProviderDescriptor) -> String? {
        guard let id = defaults?.string(forKey: Self.key + provider.id) else { return nil }
        guard Self.keeps(id, provider) else {
            defaults?.removeObject(forKey: Self.key + provider.id)
            return nil
        }
        return id
    }

    /// Full access is never a default (owner, 2026-11-22): picking it is for that chat only, and
    /// leaves the last other pick in place.
    package func remember(_ id: String, for provider: ProviderDescriptor) {
        guard Self.keeps(id, provider) else { return }
        defaults?.set(id, forKey: Self.key + provider.id)
    }

    /// A mode new chats may start in: any but the top rung (Full access, and what ranks with it).
    static func keeps(_ id: String, _ provider: ProviderDescriptor) -> Bool {
        provider.modes.first { $0.id == id }?.rung != .danger
    }

    /// Each chat's "Allow commands in Plan", by its session id ("planAllow.chat.<id>"); only kept while on.
    private static let planAllowKey = "planAllow.chat."

    package func planAllow(chat session: String) -> Bool { defaults?.bool(forKey: Self.planAllowKey + session) ?? false }

    package func remember(planAllow on: Bool, chat session: String) {
        if on { defaults?.set(true, forKey: Self.planAllowKey + session) } else { defaults?.removeObject(forKey: Self.planAllowKey + session) }
    }
}

/// Each chat's auto-compact point, by its session id ("autoCompact.chat.<id>", one small entry
/// each): a percent, 0 for off. The chat opens at it again; other chats aren't touched. Kept and
/// read under the same rule as the mode.
package struct AutoCompactMemory {
    private static let chatKey = "autoCompact.chat."
    /// Nil keeps and reads nothing.
    package let defaults: UserDefaults?

    package init(defaults: UserDefaults?) { self.defaults = defaults }

    /// The session's own point: nil when it has none, `.some(nil)` when it's Off.
    package func point(chat session: String) -> Int?? {
        guard let value = defaults?.object(forKey: Self.chatKey + session) as? Int else { return nil }
        if value == 0 { return .some(nil) }
        return ContextStore.snapPoints.contains(value) ? .some(value) : nil
    }

    package func remember(_ point: Int?, chat session: String) {
        let value: Any = point ?? 0
        defaults?.set(value, forKey: Self.chatKey + session)
    }

    /// The chat is gone for good: its point too.
    package func forget(chat session: String) { defaults?.removeObject(forKey: Self.chatKey + session) }
}
