import Foundation
import KoreCore
import Observation

@MainActor @Observable
package final class ControlsStore {
    package let provider: ProviderDescriptor
    package var mode: String
    package var planMode = false
    package var planAllow = false
    package private(set) var models: [ModelOption] = []
    package var modelId: String?
    package var effort: String?
    package var fastMode = false
    package private(set) var fastPaused = false
    package private(set) var fastOffered: Bool?
    package private(set) var fastKnown = false
    package private(set) var fastUnavailable: String?
    package var fastChanging = false
    package private(set) var remote: RemoteControl?
    package private(set) var remoteUnavailable: String?
    package var remoteChanging = false
    package private(set) var commands: [SlashCommand] = []
    package var offered: [SlashCommand] { provider.renames ? SlashCommand.withRename(commands) : commands }
    package var changedBy: String?
    package var agentChangeSeq = 0
    private let memory: ModeMemory

    private let modelsListed: (String, [ModelOption]) -> Void

    package init(provider: ProviderDescriptor, memory: ModeMemory, modelsListed: @escaping (String, [ModelOption]) -> Void = { _, _ in }) {
        self.provider = provider
        self.memory = memory
        self.modelsListed = modelsListed
        let offered = provider.availableModes(nil)
        mode = memory.mode(for: provider).flatMap { id in offered.first { $0.id == id && $0.id != "plan" }?.id } ?? provider.modes[0].id
    }

    package func remember(_ id: String) {
        guard id != "plan", provider.modes.contains(where: { $0.id == id }) else { return }
        memory.remember(id, for: provider)
    }

    package func listModels(_ fresh: [ModelOption]) {
        let merged = ModelCatalog.merged(fresh, into: models, current: modelId)
        guard merged != models else { return }
        models = merged
        modelsListed(provider.id, merged)
    }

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
            fastKnown = false
            fastOffered = nil
            fastUnavailable = nil
            (fastMode, fastPaused) = (false, false)
        case .modeChanged(let change):
            mode = change.mode
        case .planModeChanged(let change):
            planMode = change.on
        case .fastModeChanged(let report):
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

    @ObservationIgnored package var levelCap: Int?
    @ObservationIgnored package var levelCapNote: String?
    @ObservationIgnored package var arsenalCap: Int?
    @ObservationIgnored package var levelCapLifted: (@MainActor () -> Bool)?
    private var cap: Int? { levelCapLifted?() == true ? nil : levelCap }

    package var cappedModes: [ModeOption] {
        guard let levelCap = cap else { return [] }
        return provider.availableModes(currentModel).filter { $0.level > levelCap && $0.listed }
    }

    var modeOffered: Bool { availableModes.contains { $0.id == mode } }

    package var activeMode: ModeOption {
        if planMode, let plan = provider.planToggle { return plan }
        return permissionsMode
    }

    package var planning: Bool { activeMode.id == "plan" }

    func autoAllows(_ approval: Approval, railed: Bool = false) -> Bool { planAllow && planning && approval.isPermission && (railed || PlanAllowRails.mayAllow(approval)) }

    func restorePlanAllow(chat session: String) { planAllow = memory.planAllow(chat: session) }
    package func keepPlanAllow(chat session: String) { memory.remember(planAllow: planAllow, chat: session) }

    package var permissionsMode: ModeOption { provider.modes.first { $0.id == mode } ?? provider.modes[0] }

    package var currentModel: ModelOption? { models.first { $0.id == modelId } }

    package var fastModeShown: Bool { fastKnown && currentModel?.supportsFastMode == true }
    package var fastModeEnabled: Bool { fastModeShown && (fastMode || fastOffered != false) && !fastChanging }

    package var modelLabel: String { currentModel?.name ?? modelId ?? provider.name }

    package var effortLabel: String? {
        guard let effort, currentModel?.efforts.isEmpty != true else { return nil }
        return EffortScale.name(effort)
    }

    package var effortScale: [String] { EffortScale.levels(models) }
}

package struct ModeMemory {
    private static let key = "lastMode."
    package let defaults: UserDefaults?

    package init(defaults: UserDefaults?) { self.defaults = defaults }

    package func mode(for provider: ProviderDescriptor) -> String? {
        guard let id = defaults?.string(forKey: Self.key + provider.id) else { return nil }
        guard Self.keeps(id, provider) else {
            defaults?.removeObject(forKey: Self.key + provider.id)
            return nil
        }
        return id
    }

    package func remember(_ id: String, for provider: ProviderDescriptor) {
        guard Self.keeps(id, provider) else { return }
        defaults?.set(id, forKey: Self.key + provider.id)
    }

    static func keeps(_ id: String, _ provider: ProviderDescriptor) -> Bool {
        provider.modes.first { $0.id == id }?.rung != .danger
    }

    private static let planAllowKey = "planAllow.chat."

    package func planAllow(chat session: String) -> Bool { defaults?.bool(forKey: Self.planAllowKey + session) ?? false }

    package func remember(planAllow on: Bool, chat session: String) {
        if on { defaults?.set(true, forKey: Self.planAllowKey + session) } else { defaults?.removeObject(forKey: Self.planAllowKey + session) }
    }
}

package struct AutoCompactMemory {
    private static let chatKey = "autoCompact.chat."
    package let defaults: UserDefaults?

    package init(defaults: UserDefaults?) { self.defaults = defaults }

    package func point(chat session: String) -> Int?? {
        guard let value = defaults?.object(forKey: Self.chatKey + session) as? Int else { return nil }
        if value == 0 { return .some(nil) }
        return ContextStore.snapPoints.contains(value) ? .some(value) : nil
    }

    package func remember(_ point: Int?, chat session: String) {
        let value: Any = point ?? 0
        defaults?.set(value, forKey: Self.chatKey + session)
    }

    package func forget(chat session: String) { defaults?.removeObject(forKey: Self.chatKey + session) }
}
