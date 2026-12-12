import HostClient
import AppKit
import Foundation
import KoreCore
import src
import SwiftUI

@MainActor
final class ChatViewState {
    let agentMap = AgentMapState()
    let contextCard = ContextCardPresence()
    let usage = UsageState()
    let account = AccountState()
    let importer = ImportState()
    let picker = PickerState()
}

extension Chat {
    convenience init(
        provider: ProviderDescriptor, folder: URL, resume session: SessionSummary? = nil, fork: ForkPoint? = nil,
        forkedFrom: String? = nil, imported: ImportedHistory? = nil, modeMemory: ModeMemory = .shared,
        compactMemory: AutoCompactMemory = .shared
    ) {
        self.init(
            provider: provider, folder: folder, resume: session, fork: fork, forkedFrom: forkedFrom, imported: imported,
            modeMemory: modeMemory, compactMemory: compactMemory, services: AppChatServices.shared)
    }

    private var viewState: ChatViewState { unsafeDowncast(ui, to: ChatViewState.self) }

    package var transcript: TranscriptStore { unsafeDowncast(transcriptView, to: TranscriptStore.self) }
    var agentMap: AgentMapState { viewState.agentMap }
    var contextCard: ContextCardPresence { viewState.contextCard }
    var usage: UsageState { viewState.usage }
    var account: AccountState { viewState.account }
    var importer: ImportState { viewState.importer }
    var picker: PickerState { viewState.picker }

    func openUsage() {
        closePopups(keeping: .usage)
        usage.open(
            provider: provider.id,
            read: { [weak self] in
                guard let self else { throw UsageUnavailable() }
                return try await self.connect().usage()
            },
            useReset: { [weak self] credit, attempt in
                guard let self else { throw UsageUnavailable() }
                return try await self.connect().useReset(credit: credit, attempt: attempt)
            },
            shares: { [weak self] reading in
                guard let self else { return nil }
                return await self.connect().koreShares(for: reading)
            },
            cacheScope: (services as? BoxChatServices).map { "box:" + $0.connection.alias })
    }

    var accountStore: AccountStore {
        if let store = StorylineSeams.accountStore?(provider.id) { return store }
        return (services as? BoxChatServices).map { BoxAccountStores.store($0.connection) } ?? .shared
    }

    func openAccount() {
        closePopups(keeping: .account)
        let store = accountStore
        if let box = services as? BoxChatServices {
            box.connection.accounts.viewing = (box.chatId, box.folder)
        }
        store.box?.switched = { [weak self] in self?.usage.accountChanged() }
        account.open(provider: provider.id, folder: folder, store: store)
    }

    func togglePicker(_ kind: PickerState.Kind) {
        if picker.open != kind { closePopups(keeping: kind.popup) }
        picker.toggle(kind)
    }

    func signInAgain() {
        openAccount()
        let store = accountStore
        if case .signedIn(let identity) = store.status(provider.id), !identity.changeable { return }
        account.signIn()
    }

    @discardableResult
    func restoreComposerDraft(_ saved: ChatDraft, keeping files: [Attachment] = []) -> Bool {
        guard saved.provider == provider.id, saved.folder.isFileURL,
              saved.folder.standardizedFileURL == folder.standardizedFileURL else { return false }
        let before = composerDraft
        var available = files
        let restored: [Attachment] = saved.attachmentURLs.filter { $0.isFileURL && $0.path.hasPrefix("/") }.map { url in
            if let index = available.firstIndex(where: { $0.url == url }) { return available.remove(at: index) }
            return Attachment(url: url)
        }
        restoringComposerDraft = true
        draft = saved.text
        command = saved.command?.slashCommand
        attachments = restored
        restoringComposerDraft = false
        if composerDraft != before { composerDraftChanged() }
        return true
    }


    func attach(_ urls: [URL]) {
        attachments += urls.map(Attachment.init(url:))
    }

    func removeAttachment(_ id: Attachment.ID) {
        attachments.removeAll { $0.id == id }
    }

    func setAttachments(_ list: [Attachment]) {
        attachments = list
    }

    func replaceAttachment(_ id: Attachment.ID, with url: URL) {
        guard let index = attachments.firstIndex(where: { $0.id == id }) else { return }
        attachments[index] = Attachment(url: url)
    }

    static func reattach(_ sent: [Attachment]) async -> [Attachment] {
        var files: [Attachment] = []
        for file in sent {
            if let url = file.url, BoxFileRef.path(url) != nil || FileManager.default.fileExists(atPath: url.path) {
                files.append(Attachment(url: url))
            } else if file.kind == .image, let data = file.imageData, let url = await FileBytes.off({ Attachments.saveImage(data) }) {
                files.append(Attachment(url: url))
            }
        }
        return files
    }

    package func dumpLines() -> [String] {
        transcript.entries.map { e in
            let files = transcript.chips(e).map { "\($0.name):\($0.kind):\($0.thumbnail != nil)" }.joined(separator: ",")
            let kind = e.kind == .answer ? "assistant" : "\(e.kind)"
            return [kind, e.toolName ?? "", e.text, e.result ?? "", "\(e.done)", "\(e.isError)", files, e.from ?? ""]
                .joined(separator: " | ").replacingOccurrences(of: "\n", with: "⏎")
        }
    }
}

extension ModeMemory {
    @MainActor static var shared: ModeMemory {
        if let standIn { return standIn }
        let dev = StoryHost.installed || KoreReach.isDevRun(ProcessInfo.processInfo.environment)
        return ModeMemory(defaults: dev ? nil : .standard)
    }

    @MainActor package static var standIn: ModeMemory?
}

extension AutoCompactMemory {
    @MainActor static var shared: AutoCompactMemory { AutoCompactMemory(defaults: ModeMemory.shared.defaults) }
}

extension ControlsStore {
    var tint: Color? { activeMode.tint }
}

extension TranscriptStore: ChatTranscript {
    package var runningAgents: [String] { agentSummary.running.map(\.id) }
}
