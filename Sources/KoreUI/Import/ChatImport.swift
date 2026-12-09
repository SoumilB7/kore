import Foundation
import KoreCore
import src

package enum ImportRefusal: Equatable, Sendable {
    case notImportable
    case chatInUse
    case sourceBusy
    case folderMissing
    case signedOut(String)
    case failed(String)

    package var reason: String? {
        switch self {
        case .notImportable: nil
        case .chatInUse: "This chat already has a conversation."
        case .sourceBusy: "That chat is still working. Import it once it's idle."
        case .folderMissing: "This folder no longer exists."
        case .signedOut(let product): "\(product) isn't signed in. Sign in from Account in the / menu."
        case .failed(let why): "Couldn't import: \(why)"
        }
    }
}

package struct ImportSettings: Equatable, Sendable {
    package var mode: String
    package var planMode: Bool
    package var model: String?
    package var effort: String?

    package init(mode: String, planMode: Bool, model: String? = nil, effort: String? = nil) {
        self.mode = mode
        self.planMode = planMode
        self.model = model
        self.effort = effort
    }
}

extension Workspace {
    func importPreview(_ source: HandoffSource, into chat: Chat) async -> HandoffPreview? {
        guard let writer = HandoffWriters.writer(chat.provider.id), let file = await historyFile(source) else { return nil }
        let model = chat.controls.modelId ?? chat.launchModel
        return await Task.detached(priority: .userInitiated) { HandoffImport.preview(file, for: writer, model: model) }.value
    }

    package func importChat(_ source: HandoffSource, into chat: Chat, settings: ImportSettings? = nil) async -> ImportRefusal? {
        guard let tab = tab(of: chat) else { return .failed("the chat isn't open") }
        guard !chat.hasConversation, !chat.isWorking, chat.approvals.pending.isEmpty else { return .chatInUse }
        guard FileManager.default.fileExists(atPath: folder.path) else { return .folderMissing }
        guard let writer = HandoffWriters.writer(chat.provider.id), let file = await historyFile(source) else { return .notImportable }
        let store = AccountStore.shared
        if case .unknown = store.status(chat.provider.id) { await store.refresh(chat.provider.id) }
        if case .signedOut = store.status(chat.provider.id) { return .signedOut(chat.provider.usage.product) }
        let settings = settings ?? ImportSettings(
            mode: chat.controls.mode, planMode: chat.controls.planMode, model: chat.controls.modelId ?? chat.launchModel,
            effort: chat.controls.effort ?? chat.launchEffort)
        let model = settings.model
        guard let (segment, plan) = await Task.detached(priority: .userInitiated, operation: { HandoffImport.plan(file, for: writer, model: model) }).value
        else { return .notImportable }
        if busy(segment.sessionId) { return .sourceBusy }
        if segment.source == chat.provider.id, let last = segment.turns.last,
            await Registry.provider(chat.provider.id)?.historyFile(segment.sessionId, folder)?.standardizedFileURL == file.standardizedFileURL
        {
            let point = ForkPoint(from: segment.sessionId, at: chat.provider.id == "codex" ? last.id : last.lastItem)
            let fork = Chat(
                provider: chat.provider, folder: folder,
                resume: SessionSummary(id: segment.sessionId, agent: chat.provider.historyAgent, title: segment.shownTitle, updated: .now),
                fork: point, forkedFrom: segment.shownTitle)
            fork.controls.mode = settings.mode
            fork.controls.planMode = settings.planMode
            fork.launchModel = settings.model
            fork.launchEffort = settings.effort
            fork.inheritAutoCompact(from: chat)
            fork.restoreDraft(chat.draft, commands: chat.controls.commands)
            tab.chat = fork
            chat.close()
            return nil
        }
        var target = HandoffTarget(
            folder: folder, title: segment.shownTitle, model: settings.model, effort: settings.effort, mode: settings.mode,
            planMode: settings.planMode, instructions: HandoffWriters.instructions(for: writer, in: folder))
        target.untrusted = FolderTrust.shared.isRestricted(folder)
        let record: HandoffRecord
        do {
            record = try await HandoffImport.write(segment, plan, file: file, into: target, writer: writer)
        } catch CodexAppServer.Failure.rpc(code: -32601, _) {
            return .failed("\(chat.provider.usage.product) is too old to import into. Update it, then try again.")
        } catch {
            return .failed(Chat.reason(error))
        }
        let imported = Chat(
            provider: chat.provider, folder: folder,
            resume: SessionSummary(id: record.target.session, agent: chat.provider.historyAgent, title: target.title, updated: .now),
            imported: ImportedHistory(record: record, turns: plan.entries.map(\.turn)))
        imported.controls.mode = settings.mode
        imported.controls.planMode = settings.planMode
        imported.launchModel = settings.model
        imported.launchEffort = settings.effort
        imported.inheritAutoCompact(from: chat)
        imported.restoreDraft(chat.draft, commands: chat.controls.commands)
        tab.chat = imported
        chat.close()
        return nil
    }

    private func historyFile(_ source: HandoffSource) async -> URL? {
        switch source {
        case .file(let url): url
        case .session(let provider, let id):
            if let file = StorylineSeams.historyFile?(provider, id) { file } else { await Registry.provider(provider)?.historyFile(id, folder) }
        }
    }

    func importInspect(_ source: HandoffSource, into chat: Chat) async -> Result<HandoffPreview, HandoffReadError> {
        guard let writer = HandoffWriters.writer(chat.provider.id) else { return .failure(HandoffReadError("This chat's CLI can't import")) }
        guard let file = await historyFile(source) else { return .failure(HandoffReadError("Its file wasn't found")) }
        let model = chat.controls.modelId ?? chat.launchModel
        return await Task.detached(priority: .userInitiated) { HandoffImport.inspect(file, for: writer, model: model) }.value
    }

    func busy(_ session: String) -> Bool {
        tabs.contains { tab in
            guard tab.agent == nil, let chat = tab.chat, chat.sessionId == session else { return false }
            return chat.isWorking || !chat.approvals.pending.isEmpty
        }
    }
}

enum ImportMapping {
    static func settings(_ preview: HandoffPreview, into target: Provider, model: ModelOption?) -> ImportSettings? {
        guard let source = Registry.provider(preview.format) else { return nil }
        let options = source.modes + [source.planToggle].compactMap { $0 }
        let rung = preview.mode.flatMap { mode in options.first { $0.id == mode } }?.rung
        let available = target.availableModes(model)
        var settings = ImportSettings(mode: available.first?.id ?? target.modes[0].id, planMode: false, model: model?.id)
        if rung == .plan {
            if target.planToggle != nil {
                settings.planMode = true
            } else if let plan = available.first(where: { $0.rung == .plan }) {
                settings.mode = plan.id
            }
        } else {
            let ladder: [Rung?] =
                switch rung {
                case .danger?: [.danger, .edits, nil]
                case .auto?: [.auto, .edits, nil]
                case .edits?: [.edits, nil]
                default: [nil]
                }
            if let mode = ladder.lazy.compactMap({ step in available.first { $0.rung == step } }).first { settings.mode = mode.id }
        }
        return settings
    }
}
