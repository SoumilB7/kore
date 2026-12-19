import Foundation
import KoreCore

package struct ArsenalRefusal: Error, Sendable {
    package let message: String
    package init(_ message: String) { self.message = message }
}

package struct ArsenalOptions: Sendable {
    package struct Model: Sendable {
        package let id: String
        package let name: String
        package let efforts: [String]
    }

    package struct Mode: Sendable {
        package let id: String
        package let label: String
        package let allowed: Bool
    }

    package let models: [Model]
    package let model: String?
    package let effort: String?
    package let modes: [Mode]
    package let mode: String
    package let fast: Bool?
}

extension Chat {
    // Codex's Read only mode reads any file on the machine without asking, so it ranks above Claude's Edit modes.
    nonisolated package static func modeLevel(_ id: String) -> Int {
        switch id {
        case "plan": 0
        case "default", "dontAsk": 1
        case "acceptEdits": 2
        case "readOnly": 3
        case "askForApproval": 4
        case "auto", "approveForMe": 5
        default: top
        }
    }

    nonisolated package static let top = 6

    package var arsenalRank: (id: String, unreviewed: Bool) {
        let id = provider.planToggle == nil ? controls.activeMode.id : controls.permissionsMode.id
        return (id, controls.planning && controls.planAllow)
    }

    func arsenalMayMove(to id: String, under caller: Chat? = nil) -> Bool {
        if let cap = controls.arsenalCap, let level = provider.modes.first(where: { $0.id == id })?.level, level > cap { return false }
        if let caller, caller !== self {
            let planning = id == "plan" || provider.planToggle?.id == id
            // Codex's Plan switch leaves sandbox and approvals unchanged, so a Codex chat ranks by its permissions mode.
            let rankId = provider.planToggle?.id == id ? controls.permissionsMode.id : id
            let ceiling = caller.arsenalRank
            guard rankId == arsenalRank.id || Self.modeLevel(rankId) < Self.top else { return false }
            return Self.noFreer(rankId, unreviewed: planning && controls.planAllow, than: ceiling.id, unreviewed: ceiling.unreviewed)
        }
        let now = arsenalRank
        if id == "plan" { return controls.planning || Self.noFreer(id, unreviewed: controls.planAllow, than: now.id, unreviewed: now.unreviewed) }
        return Self.noFreer(id, unreviewed: false, than: now.id, unreviewed: now.unreviewed)
    }

    package func arsenalLowers(to said: String) -> Bool {
        let said = said.lowercased()
        guard let mode = arsenalOptions(under: nil).modes.first(where: { $0.id.lowercased() == said || $0.label.lowercased() == said }) else { return false }
        let planning = mode.id == "plan" || provider.planToggle?.id == mode.id
        let rankId = provider.planToggle?.id == mode.id ? controls.permissionsMode.id : mode.id
        let now = arsenalRank
        return rankId != now.id && Self.noFreer(rankId, unreviewed: planning && controls.planAllow, than: now.id, unreviewed: now.unreviewed)
    }

    nonisolated package static func noFreer(_ id: String, unreviewed: Bool, than other: String, unreviewed otherUnreviewed: Bool) -> Bool {
        let (id, other) = (ranked(id, unreviewed: unreviewed), ranked(other, unreviewed: otherUnreviewed))
        if modeLevel(other) >= top { return true }
        if id == "acceptEdits", other == "auto" { return false }
        return modeLevel(id) <= modeLevel(other)
    }

    nonisolated package static func mayGive(_ id: String, under other: String, unreviewed: Bool) -> Bool {
        modeLevel(id) < top && noFreer(id, unreviewed: false, than: other, unreviewed: unreviewed)
    }

    nonisolated static func ranked(_ id: String, unreviewed: Bool) -> String {
        unreviewed && modeLevel(id) < modeLevel("auto") ? "auto" : id
    }

    package var arsenalOptions: ArsenalOptions { arsenalOptions(under: nil) }

    package func arsenalOptions(under caller: Chat?) -> ArsenalOptions {
        var modes = controls.availableModes.filter(\.listed)
        if let plan = provider.planToggle, !modes.contains(where: { $0.id == plan.id }) { modes.insert(plan, at: 0) }
        return ArsenalOptions(
            models: controls.models.map { .init(id: $0.id, name: $0.name, efforts: $0.efforts) },
            model: controls.currentModel?.id ?? controls.modelId,
            effort: controls.effort,
            modes: modes.map { .init(id: $0.id, label: $0.label, allowed: arsenalMayMove(to: $0.id, under: caller)) },
            mode: controls.activeMode.id,
            fast: controls.fastModeShown ? controls.fastMode : nil)
    }

    package func arsenalRename(_ title: String, taken: [String]) -> Result<String, ArsenalRefusal> {
        switch Self.arsenalName(title, taken: taken) {
        case .failure(let refusal): return .failure(refusal)
        case .success(let clean):
            rename(clean)
            return .success("Renamed.")
        }
    }

    package static func arsenalName(_ title: String, taken: [String]) -> Result<String, ArsenalRefusal> {
        let dropped: Set<Unicode.GeneralCategory> = [.control, .format, .lineSeparator, .paragraphSeparator]
        let clean = String(String.UnicodeScalarView(title.unicodeScalars.filter { !dropped.contains($0.properties.generalCategory) }))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return .failure(.init("A name needs some text.")) }
        guard clean.count <= 100 else { return .failure(.init("A name can be 100 characters at most.")) }
        guard !taken.contains(where: { $0.caseInsensitiveCompare(clean) == .orderedSame }) else {
            return .failure(.init("Another open chat is named that."))
        }
        return .success(clean)
    }

    package func arsenalModel(_ name: String) -> Result<String, ArsenalRefusal> {
        let models = controls.models.isEmpty ? (services.onBox ? [] : ArsenalModels.seen[provider.id] ?? []) : controls.models
        guard !models.isEmpty else { return .failure(.init("Kore doesn't have this CLI's models yet. Try again after its first turn.")) }
        let option: ModelOption
        switch ArsenalModels.find(name, in: models, cli: "This chat") {
        case .success(let found): option = found
        case .failure(let refusal): return .failure(refusal)
        }
        guard option.id != controls.modelId else { return .success("Already \(option.name).") }
        setModel(option)
        note("Arsenal · model \(option.name)")
        return .success("Model \(option.name).")
    }

    package func arsenalEffort(_ level: String) -> Result<String, ArsenalRefusal> {
        let offered = controls.currentModel?.efforts ?? []
        guard let match = offered.first(where: { $0.lowercased() == level.lowercased() }) else {
            return .failure(.init(offered.isEmpty ? "This chat's model has no effort setting." : "This model offers: " + offered.joined(separator: ", ")))
        }
        guard match != controls.effort else { return .success("Already \(match).") }
        setEffort(match)
        note("Arsenal · effort \(match)")
        return .success("Effort \(match).")
    }

    package func arsenalFast(_ on: Bool) -> Result<String, ArsenalRefusal> {
        guard controls.fastModeEnabled else { return .failure(.init(controls.fastUnavailable ?? "This chat's model has no fast mode.")) }
        guard on != controls.fastMode else { return .success(on ? "Already fast." : "Already standard speed.") }
        setFastMode(on)
        note(on ? "Arsenal · fast mode on" : "Arsenal · fast mode off")
        return .success(on ? "Fast mode on." : "Fast mode off.")
    }

    package func arsenalPlanAllow(_ on: Bool, under caller: Chat? = nil) -> Result<String, ArsenalRefusal> {
        guard on != controls.planAllow else { return .success(on ? "Already on." : "Already off.") }
        if on {
            let caller = caller === self ? nil : caller
            let ceiling = (caller ?? self).arsenalRank
            let planned = provider.planToggle == nil ? "plan" : controls.permissionsMode.id
            guard Self.noFreer(planned, unreviewed: true, than: ceiling.id, unreviewed: ceiling.unreviewed),
                (caller ?? self).alwaysAllowed || !alwaysAllowed
            else { return .failure(.init(Self.planAllowLine)) }
        }
        setPlanAllow(on)
        note(on ? "Arsenal · Allow commands in Plan on" : "Arsenal · Allow commands in Plan off")
        return .success(on ? "Allow commands in Plan on: while planning, commands run as in Auto." : "Allow commands in Plan off.")
    }

    static let planAllowLine = "Allow commands in Plan ranks like Auto: only a chat at Auto or above turns it on."

    package func arsenalMode(_ id: String, under caller: Chat? = nil) -> Result<String, ArsenalRefusal> {
        let caller = caller === self ? nil : caller
        let options = arsenalOptions(under: caller)
        guard let mode = options.modes.first(where: { $0.id.lowercased() == id.lowercased() || $0.label.lowercased() == id.lowercased() }) else {
            return .failure(.init("This chat's modes: " + options.modes.map(\.id).joined(separator: ", ")))
        }
        guard mode.id != options.mode else { return .success("Already \(mode.label).") }
        guard mode.allowed else {
            if let caller {
                if Self.modeLevel(mode.id) >= Self.top { return .failure(.init("Only you can set \(mode.label): other chats stop at Auto.")) }
                return .failure(.init("\(mode.label) would let this chat do more on its own than \(caller.controls.activeMode.label) lets the chat asking: only you can."))
            }
            if Self.modeLevel(mode.id) > Self.modeLevel(options.mode) {
                return .failure(.init("Only you can raise a chat's mode. \(mode.label) is above \(controls.activeMode.label)."))
            }
            return .failure(.init(mode.id == "plan"
                ? "“Allow commands in Plan” is on here, so Plan would approve commands by itself: only you can switch to it."
                : "Edit automatically accepts edits Auto would review: only you can switch to it."))
        }
        // Change mode only after the answer is sent: leaving Codex Full access drops the connection the answer uses.
        let plan = provider.planToggle?.id == mode.id
        Task { @MainActor [self] in
            if plan { setPlanMode(true) } else { setMode(mode.id, remember: false, raises: caller == nil) }
            note("Arsenal · mode \(mode.label)" + (caller.map { " · by \($0.shortID)" } ?? ""))
        }
        let ends = provider == .codex && !plan && mode.id != CodexModes.fullAccess && arsenal != nil && !services.onBox
        return .success(ends ? "Mode \(mode.label). Kore access ends with it: Codex's sandbox blocks it there." : "Mode \(mode.label).")
    }

    package func arsenalAutoCompact(_ said: String) -> Result<String, ArsenalRefusal> {
        let word = said.trimmingCharacters(in: .whitespaces).lowercased().replacingOccurrences(of: "%", with: "")
        let point: Int?
        if word == "off" {
            point = nil
        } else if let n = Int(word), ContextStore.snapPoints.contains(n) {
            point = n
        } else {
            return .failure(.init("Auto-compact points: " + ContextStore.snapPoints.map { "\($0)" }.joined(separator: ", ") + " or off."))
        }
        let line = point.map { "Auto-compact at \($0)%." } ?? "Auto-compact off."
        guard point != context.autoCompactAt else { return .success("Already: " + line.lowercased()) }
        setAutoCompact(point)
        note("Arsenal · auto-compact " + (point.map { "\($0)%" } ?? "off"))
        return .success(line)
    }

    package func arsenalCompact() -> Result<String, ArsenalRefusal> {
        if canCompact {
            compact()
            return .success("Compacting.")
        }
        guard status.sessionId != nil, !context.compacting else { return .failure(.init("Nothing to compact now.")) }
        compactAfterTurn = true
        return .success("Compacts when this turn ends.")
    }
}
