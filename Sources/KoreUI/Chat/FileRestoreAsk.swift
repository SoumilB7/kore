import AppKit
import KoreCore
import src
import SwiftUI

/// "Restore files too", a rollback notice's button: one Kore popup lists what a restore does now
/// (each file changed, made or deleted by the cut turns, and any left as it is, with why) and
/// asks once. Restored, the notice under it says what was done.
@MainActor
enum FileRestoreAsk {
    static func ask(_ chat: Chat, in window: NSWindow?) {
        Task { @MainActor in
            guard let plan = await chat.refreshRestoreOffer(), !plan.items.isEmpty else { return }
            let question = AskQuestion(
                title: "Restore \(plan.items.count) \(plan.items.count == 1 ? "file" : "files") as they were?",
                detail: detail(plan, folder: chat.folder), choices: [AskChoice("Cancel", .cancel), AskChoice("Restore", .accent)],
                preferred: 1, key: "restore-files")
            guard await KoreAsk.shared.ask(question, in: window).choice == 1 else { return }
            await chat.restoreFiles()
        }
    }

    /// Lines kept in the list; the rest are counted.
    static let shown = 12

    /// One line per file: what happens to it, its path in the folder; then those left alone.
    static func detail(_ plan: FileRestorePlan, folder: URL) -> String {
        func name(_ path: String) -> String { ToolText.relative(path, in: folder) }
        let verbs: [FileRestorePlan.Kind: String] = [.changed: "Put back", .made: "Removed", .deleted: "Made again"]
        var lines = plan.items.prefix(shown).map { "\(verbs[$0.kind] ?? "") · \(name($0.path))" }
        if plan.items.count > shown { lines.append("and \(plan.items.count - shown) more") }
        if !plan.skipped.isEmpty {
            lines.append("")
            lines += plan.skipped.prefix(shown).map { "Left as it is · \(name($0.path)) (\(Chat.why($0.why)))" }
            if plan.skipped.count > shown { lines.append("and \(plan.skipped.count - shown) more") }
        }
        lines.append("")
        lines.append("What it replaces or removes goes to the Trash.")
        return lines.joined(separator: "\n")
    }
}

/// A rollback notice that offers a restore: its words, then the offer as a button while it stands,
/// on the newest rollback's notice only (an older one's click can't restore the newer offer).
struct RolledBackNotice: View {
    let entry: TranscriptStore.Entry
    let actions: TranscriptActions

    var body: some View {
        HStack(spacing: Space.sm) {
            Text(Chat.rolledBackLine)
                .font(TextStyle.body)
                .foregroundStyle(Theme.secondary)
                .storyMark(StoryID.Transcript.rolledBack(entry.id))
            if let count = actions.restoreOffer(entry) {
                Button(Chat.restoreLabel(count)) { actions.restoreFiles() }
                    .buttonStyle(.plain)
                    .font(TextStyle.body)
                    .foregroundStyle(Theme.accent)
                    .storyID(StoryID.Transcript.restoreFiles(entry.id)) { actions.restoreFiles() }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension StoryID.Transcript {
    /// A rollback notice's "Restore files too · N files", by the notice's entry.
    package static func restoreFiles(_ notice: UUID) -> StoryID { StoryID(.transcript, "restorefiles", key: notice.uuidString) }
    /// A rollback notice that carried an offer: its words.
    package static func rolledBack(_ notice: UUID) -> StoryID { StoryID(.transcript, "rolledback", key: notice.uuidString) }
}
