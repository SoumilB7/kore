import src
import SwiftUI

struct AgentsButton: View {
    let chat: Chat
    let height: CGFloat
    @StateObject private var hovered = Local(false)

    var body: some View {
        let summary = chat.transcript.agentSummary
        let agents = summary.total > 0
        if agents {
            let running = !summary.running.isEmpty
            let filled = hovered.value || chat.agentMap.isOpen
            let stack = running ? TranscriptStore.distinctShapes(summary.running) : summary.first
            Button {
                chat.agentMap.toggle()
            } label: {
                HStack(spacing: Space.sm) {
                    if running {
                        RunningTrack(indexes: stack.map(\.index), background: stack.allSatisfy(\.background), bare: filled)
                    } else {
                        HStack(spacing: -Size.avatarOverlap) {
                            ForEach(stack) { agent in
                                AgentAvatar(
                                    index: agent.index, name: agent.name, status: agent.status,
                                    background: agent.background, place: .title)
                                    .opacity(Theme.dimmed)
                            }
                        }
                    }
                    Text("\(Self.count(summary))")
                        .font(Chrome.labelDigits)
                        .foregroundStyle(running ? Theme.text : Theme.secondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, Space.md)
                .frame(height: height)
                .hoverFill(filled, chat.agentMap.isOpen ? Theme.surface : Theme.tabHover,
                           radius: Radius.control)
                .overlay(alignment: .topTrailing) {
                    if let point = point(summary) {
                        Circle().fill(point).frame(width: Size.statusPoint, height: Size.statusPoint)
                            .padding(Size.statusPointInset)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { hovered.value = $0 }
            .keyboardShortcut("a", modifiers: [.command, .shift])
            .tip("\(Self.label(summary)) (⇧⌘A)")
            .accessibilityLabel(Text("Agent map"))
            .accessibilityValue(Text(help(summary)))
        }
    }

    private func unseenFailure(_ summary: TranscriptStore.AgentSummary) -> Bool {
        summary.failed.contains { !chat.agentMap.seenFailures.contains($0) }
    }

    private func point(_ summary: TranscriptStore.AgentSummary) -> Color? {
        if summary.waiting { return Theme.warning }
        return unseenFailure(summary) ? Theme.danger : nil
    }

    private func help(_ summary: TranscriptStore.AgentSummary) -> String {
        if summary.waiting { return "An agent is waiting for your permission" }
        if unseenFailure(summary) { return "An agent failed" }
        return summary.running.isEmpty ? Self.label(summary) : "Agents are working"
    }

    static func count(_ summary: TranscriptStore.AgentSummary) -> Int {
        if !summary.running.isEmpty { return summary.running.count }
        return summary.count == 0 ? summary.stopped : summary.total
    }

    static func label(_ summary: TranscriptStore.AgentSummary) -> String {
        if !summary.running.isEmpty { return "\(summary.running.count) running" }
        if summary.count == 0 { return "\(summary.stopped) stopped" }
        return summary.total == 1 ? "1 agent" : "\(summary.total) agents"
    }
}
