import AgentTools
import Foundation
import LinkProtocol
import src

@MainActor
enum HostMeta {
    static let bodyCap = 4 * 1024

    static func level(_ mode: ModeOption) -> ModeLevel { ModeLevel(rawValue: mode.level) ?? .danger }

    static func providers(calls: Bool = false, installed: [String: Bool] = [:]) -> [ProviderInfo] {
        Registry.all.map { p in
            var info = ProviderInfo(
                id: p.id, name: p.name,
                modes: p.modes.map { ModeInfo(id: $0.id, label: $0.label, level: level($0), listed: $0.listed) },
                planToggle: p.planToggle.map { PlanToggleInfo(id: $0.id, label: $0.label) },
                features: ProviderFeatures(effort: true, fastMode: p.fastMode), calls: calls ? LinkPolicy.callable : nil)
            info.installed = installed[p.id]
            return info
        }
    }

    static func modeID(_ hc: HostChat) -> String { hc.chat?.controls.mode ?? hc.record.mode ?? hc.provider.modes[0].id }

    static func planOn(_ hc: HostChat) -> Bool { hc.provider.planToggle != nil && (hc.chat?.controls.planMode ?? hc.record.planMode ?? false) }

    static func facts(_ hc: HostChat, raise: Bool = false) -> LinkPolicy.ChatFacts {
        let provider = hc.provider
        let modes = Dictionary(provider.modes.map { ($0.id, level($0)) }, uniquingKeysWith: { a, _ in a })
        let current = modes[modeID(hc)] ?? .danger
        let asked = Dictionary((hc.chat?.approvals.pending ?? []).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let cards = Dictionary(
            self.cards(hc, raise: raise).map { card in
                let approval = asked[card.id]
                return (
                    card.id,
                    LinkPolicy.ChatFacts.Card(
                        kind: card.kind, digest: card.digest, canAlwaysAllow: approval?.canAlwaysAllow ?? false, command: approval?.command,
                        cwd: approval?.cwd)
                )
            }, uniquingKeysWith: { a, _ in a })
        let commands = hc.commands
        return LinkPolicy.ChatFacts(
            level: current, planOn: planOn(hc), modes: modes, cards: cards,
            commands: Set(commands.filter { $0.kind != .kore }.map(\.name)), koreEntries: Set(commands.filter { $0.kind == .kore }.map(\.name)),
            planToggle: provider.planToggle != nil)
    }

    static func controls(_ hc: HostChat) -> LinkProtocol.ChatControls {
        var made = kept(hc)
        made.draftRev = hc.record.draftRev
        let draft = hc.record.draft ?? ""
        made.draft = draft.utf8.count <= LinkPolicy.maxText ? draft : nil
        made.draftFiles = hc.record.draftFiles
        if hc.chat == nil, let point = hc.record.autoCompact { made.autoCompactAt = point == 0 ? nil : point }
        if hc.chat == nil {
            if let fast = hc.record.fast { made.fast = fast }
            if let allow = hc.record.planAllow { made.planAllow = allow }
        }
        made.login = hc.record.provider == "claude" ? hc.record.account ?? LinkAccount.main : nil
        return made
    }

    private static func kept(_ hc: HostChat) -> LinkProtocol.ChatControls {
        if let chat = hc.chat { return controls(of: chat) }
        var kept =
            hc.record.controls
            ?? LinkProtocol.ChatControls(
                modelId: hc.record.modelId, effort: hc.record.effort, fast: nil, fastOffered: false, planAllow: false, contextPct: nil,
                autoCompactAt: nil, compacting: false, remote: .off)
        kept.compacting = false
        if let fast = hc.record.fast { kept.fast = fast }
        kept.planAllow = hc.record.planAllow ?? false
        return kept
    }

    static func controls(of chat: Chat) -> LinkProtocol.ChatControls {
        let c = chat.controls
        let usage = chat.context.usage
        let window = usage?.window.flatMap { $0 > 0 ? $0 : nil }
        let pct = usage.flatMap { u in window.map { min(100, u.used * 100 / $0) } }
        let remote: LinkProtocol.ChatControls.Remote =
            if c.remoteChanging { .changing } else if c.remote != nil { .on } else if c.remoteUnavailable != nil { .unavailable } else { .off }
        return LinkProtocol.ChatControls(
            modelId: c.modelId ?? chat.launchModel, effort: c.effort ?? chat.launchEffort, fast: c.fastKnown ? c.fastMode : chat.launchFastMode,
            fastOffered: c.fastModeShown, planAllow: c.planAllow, contextPct: pct, autoCompactAt: chat.context.autoCompactAt,
            compacting: chat.context.compacting, remote: remote, contextUsed: usage?.used, contextWindow: window)
    }

    static func cli(_ provider: String, _ models: [ModelOption]) -> CLIState {
        CLIState(
            provider: provider,
            models: models.map { .init(id: $0.id, name: $0.name, efforts: $0.efforts, fast: $0.supportsFastMode, auto: $0.supportsAutoMode) },
            effortScale: EffortScale.levels(models))
    }

    static func meta(_ hc: HostChat, raise: Bool = false) -> ChatMeta {
        let facts = facts(hc, raise: raise)
        let allowed = LinkPolicy.allowedModes(facts, control: raise ? .full : .standard)
        let chat = hc.chat
        let state: ChatMeta.State =
            if let chat, !chat.approvals.pending.isEmpty || chat.approvals.offerImplementPlan { .needsYou }
            else if chat?.isWorking == true { .working }
            else { .idle }
        let commands = hc.commands
            .filter { $0.kind != .kore && LinkPolicy.listed($0.name) }
            .prefix(200)
            .map { LinkSlash(name: $0.name, description: String($0.description.prefix(100)), kind: $0.kind == .skill ? .skill : .command) }
        var made = ChatMeta(
            id: hc.id, provider: hc.provider.id, title: hc.title, state: state,
            mode: .init(id: modeID(hc), level: facts.level, planOn: hc.provider.planToggle != nil ? planOn(hc) : nil),
            modeIds: (chat?.controls.availableModes ?? hc.provider.modes).map(\.id), allowedModeIds: allowed.sorted(),
            model: chat?.controls.currentModel?.name ?? hc.record.modelId, queued: chat.map { $0.queuedCount + $0.heldCount } ?? 0, running: chat?.isBusy ?? false,
            cards: cards(hc, raise: raise), can: .init(send: !(chat?.accountRestartPending ?? false), stop: chat?.isWorking ?? false, close: true),
            commands: Array(commands))
        if var owner = hc.record.owner, hc.isReplica || owner.gen > 0 {
            if hc.isReplica { owner.followed = hc.followedByOthers }
            made.owner = owner
        }
        if hc.isFrozen { made.moving = true }
        if let chat { made.background = .of(agents: chat.transcriptView.runningAgents.count, commands: chat.commands.stoppable.count) }
        made.lastAt = hc.record.lastAt ?? Int64(hc.record.created) * 1000
        made.last = hc.record.last
        made.sessionId = chat?.sessionId ?? hc.record.session
        if let chat, chat.arsenalReportsHeld { made.reportsHeld = chat.pendingReports.count }
        if hc.record.reminderGen != nil { made.reminder = hc.record.reminder }
        if !hc.ownedHere { made.can.send = false }
        made.controls = controls(hc)
        made.arsenal = hc.arsenal ?? "off"
        made.arsenalRev = hc.record.arsenalRev ?? 0
        if hc.lowerHeld != nil { made.arsenalUnavailable = HostChat.heldLine }
        made.opener = hc.record.opener
        made.openerGen = hc.openerGen
        let rules = hc.agentRules.filter { $0.revoked != true }
        if !rules.isEmpty { made.agentRules = rules.map { LinkAgentRule(rule: $0.rule, by: $0.by, tier: $0.tier, at: $0.at, lapsed: $0.lapsed) } }
        return made
    }

    static func kind(_ approval: Approval) -> LinkCard.Kind {
        if approval.signIn { return .signIn }
        if approval.plan != nil { return .plan }
        if !approval.questions.isEmpty { return .questions }
        return .permission
    }

    static let implementActions: [CardAction] = [
        .init(id: .implement, label: CardLabels.Implement.implement, style: .primary), .init(id: .stay, label: CardLabels.Implement.stay, style: .neutral),
    ]

    static func cards(_ hc: HostChat, raise: Bool = false) -> [LinkCard] {
        guard let chat = hc.chat else { return [] }
        var out = chat.approvals.pending.map { card($0, in: chat, raise: raise) }
        if chat.approvals.offerImplementPlan {
            let actions = implementActions
            let title = CardLabels.Implement.title
            let plan = chat.readyPlan
            let body = plan.map { LinkProjection.capped($0, bodyCap) }
            let digest = LinkCardDigest(kind: .planReady, title: title, detail: nil, body: nil, plan: plan, questions: nil, actions: actions).digest
            out.append(LinkCard(
                id: chat.approvals.planReadyCard, kind: .planReady, title: title, body: body?.text, bodyLen: body?.cut == true ? body?.length : nil,
                actions: actions, digest: digest))
        }
        return out
    }

    static func fullContent(_ approval: Approval) -> String? { approval.plan ?? approval.body }

    static func card(_ approval: Approval, in chat: Chat, raise: Bool = false) -> LinkCard {
        let agent: String? =
            switch approval.agent {
            case .main: nil
            case .sub(let id): chat.transcriptView.agent(id)?.name ?? id
            }
        let kind = kind(approval)
        let body = fullContent(approval).map { LinkProjection.capped($0, bodyCap) }
        let actions: [CardAction]
        var questions: [LinkQuestion]?
        switch kind {
        case .signIn, .unknown:
            actions = []
        case .plan:
            actions = [
                .init(id: .approvePlan, label: CardLabels.Plan.approve, style: .primary),
                .init(id: .approvePlanAcceptEdits, label: CardLabels.Plan.autoAccept, style: .neutral, refused: raise ? nil : true),
                .init(id: .keepPlanning, label: CardLabels.Plan.keepPlanning, style: .neutral),
            ]
        case .questions:
            questions = approval.questions.map { q in
                LinkQuestion(
                    id: q.id, text: q.text, header: q.header,
                    options: q.options.map { .init(label: $0.label, description: $0.description, preview: $0.preview) }, multiple: q.multiple,
                    secret: q.secret, other: q.other)
            }
            actions = [.init(id: .submitAnswers, label: CardLabels.Question.submit, style: .primary), .init(id: .deny, label: CardLabels.Question.skip, style: .neutral)]
        case .permission, .planReady:
            actions = LinkProjection.permissionActions(approval)
        }
        let digest = LinkCardDigest(
            kind: kind, title: approval.title, detail: approval.detail, body: approval.body, plan: approval.plan, questions: questions,
            actions: actions
        ).digest
        return LinkCard(
            id: approval.id, kind: kind, title: approval.title, detail: approval.detail, body: body?.text,
            bodyLen: body?.cut == true ? body?.length : nil, plan: nil, questions: questions, agent: agent, actions: actions, digest: digest)
    }
}
