import src
import SwiftUI

struct AgentTabView: View {
    let chat: Chat
    let id: String
    let workspace: Workspace
    @Environment(\.chatColumn) private var column

    var body: some View {
        _ = chat.transcript.agentsVersion
        let info = chat.transcript.agent(id)
        return VStack(spacing: 0) {
            if let info {
                crumb(info)
                    .storyID(StoryID.AgentTab.crumb)
                AgentTabTimeline(chat: chat, id: id, prompt: info.prompt)
                    .onAppear { chat.loadAgentIfNeeded(id) }
                    .environment(\.openURL, OpenURLAction { [workspace, chat] url in
                        workspace.openLink(url, from: chat.folder)
                        return .handled
                    })
                footer(info)
                    .padding(.horizontal, column.composerPadding)
                    .padding(.bottom, Space.xxxl)
                    .frame(maxWidth: column.composerMaxWidth)
            } else {
                Text("This agent isn't in the chat any more.")
                    .font(TextStyle.body)
                    .foregroundStyle(Theme.tertiary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func crumb(_ info: TranscriptStore.AgentInfo) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: Space.sm) {
                CrumbLink(chat: chat) { backToChat() }
                    .storyID(StoryID.AgentTab.chatLink(info.id))
                ForEach(ancestors(of: info), id: \.id) { parent in
                    chevron
                    Button {
                        workspace.openAgent(parent.id, of: chat)
                    } label: {
                        HStack(spacing: Space.xs) {
                            AgentAvatar(
                                index: parent.index, name: parent.name, status: parent.status, background: parent.background,
                                place: .crumb)
                            Text(parent.name).font(TextStyle.label).foregroundStyle(Theme.secondary).lineLimit(1)
                        }
                    }
                    .buttonStyle(.plain)
                    .storyID(StoryID.AgentTab.ancestor(info.id, parent.id))
                }
                chevron
                AgentAvatar(index: info.index, name: info.name, status: info.status, background: info.background, place: .crumb)
                Text(info.name)
                    .font(TextStyle.labelMedium)
                    .foregroundStyle(AgentAvatar.hue(info.index))
                    .lineLimit(1)
                    .layoutPriority(1)
                Spacer(minLength: Space.md)
                AgentMeter(info: info)
            }
            .padding(.horizontal, column.padding)
            .frame(height: Size.crumb)
            Rectangle().fill(Theme.border).frame(height: Stroke.hairline)
        }
    }

    private var chevron: some View {
        Image(systemName: "chevron.right").font(Glyph.chevron).foregroundStyle(Theme.tertiary)
    }

    private func ancestors(of info: TranscriptStore.AgentInfo) -> [TranscriptStore.AgentInfo] {
        var chain: [TranscriptStore.AgentInfo] = []
        var parent = info.parent
        while let id = parent, let agent = chat.transcript.agent(id) {
            chain.insert(agent, at: 0)
            parent = agent.parent
        }
        return chain
    }

    private func footer(_ info: TranscriptStore.AgentInfo) -> some View {
        HStack(spacing: Space.md) {
            AgentAvatar(index: info.index, name: info.name, status: info.status, background: info.background, place: .approval)
            Group {
                switch info.status {
                case .running, .stopped:
                    if let ask = chat.approvals.ask(agent: info.id) {
                        Text("\(NeedsYou.line(ask)) · its card is in “\(chat.title)”")
                            .foregroundStyle(Theme.text)
                            .storyMark(StoryID.AgentTab.back(info.id).part(.needsYou))
                    } else {
                        Text("A sub-agent of “\(chat.title)”. It answers to that chat.")
                            .foregroundStyle(Theme.secondary)
                    }
                case .finished:
                    Text("Finished · \(info.duration.map(AgentMeter.clock) ?? "")")
                        .foregroundStyle(Theme.secondary)
                case .failed:
                    Text("Failed · \(info.result ?? "")")
                        .foregroundStyle(Theme.danger)
                }
            }
            .font(TextStyle.label)
            .lineLimit(2)
            Spacer(minLength: Space.md)
            AdaptiveButtons {
                if info.status == .running {
                    Button {
                        chat.stopAgent(info.id)
                    } label: {
                        Label("Stop agent", systemImage: "stop.fill").labelStyle(.titleAndIcon)
                    }
                    .buttonStyle(SubtleButtonStyle())
                    .storyID(StoryID.AgentTab.stop(info.id))
                }
                Button("Back to chat") { backToChat() }
                    .buttonStyle(SubtleButtonStyle(prominent: true))
                    .storyID(StoryID.AgentTab.back(info.id))
            }
            .fixedSize()
        }
        .padding(.horizontal, Space.xxl)
        .padding(.vertical, Space.lg)
        .panel(.panel)
    }

    private func backToChat() {
        workspace.reveal(chat)
    }
}

private struct AgentTabTimeline: View {
    let chat: Chat
    let id: String
    let prompt: String?
    @Environment(\.chatColumn) private var column
    @StateObject private var following = Held(true)
    @StateObject private var gesturing = Held(false)
    @StateObject private var geometry = Held((height: CGFloat(0), offset: CGFloat(0)))
    @StateObject private var shift = ScrollShift()

    private static let end = "agent-end"
    private static let atBottom: CGFloat = 50

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if let prompt, !prompt.isEmpty {
                        AgentTabPrompt(text: prompt)
                            .padding(.vertical, Layout.Timeline.itemPadding)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Color.clear.frame(height: Layout.Timeline.itemPadding)
                    AgentTimelineRows(chat: chat, id: id)
                    Color.clear.frame(height: Stroke.hairline).id(Self.end)
                        .storyID(StoryID.AgentTab.end)
                }
                .padding(.horizontal, column.padding)
                .padding(.top, Layout.Transcript.top)
                .padding(.bottom, Layout.Transcript.bottom)
                .frame(maxWidth: column.maxWidth, alignment: .leading)
                .frame(maxWidth: .infinity)
                .background(alignment: .topLeading) {
                    ScrollShift.Finder(shift).frame(width: Stroke.hairline, height: Stroke.hairline)
                }
            }
            .defaultScrollAnchor(.bottom, for: .initialOffset)
            .defaultScrollAnchor(.bottom, for: .alignment)
            .onScrollPhaseChange { old, new, context in
                gesturing.value = new != .idle
                if new == .interacting {
                    following.value = false
                    shift.release()
                } else if new == .idle, old == .interacting || old == .decelerating {
                    let g = context.geometry
                    following.value = g.contentOffset.y + g.containerSize.height >= g.contentSize.height - Self.atBottom
                }
            }
            .onScrollGeometryChange(for: [CGFloat].self) {
                [$0.contentSize.height, $0.contentOffset.y, $0.containerSize.height, $0.containerSize.width]
            } action: { old, new in
                if following.value, old.count == new.count, old[3] > 0, new[3] != old[3] { shift.hold(.end, until: Date() + 0.5) }
                scrolled(new, proxy)
            }
        }
    }

    private func scrolled(_ new: [CGFloat], _ proxy: ScrollViewProxy) {
        let (height, offset, visible) = (new[0], new[1], new[2])
        let endHeld = following.value && shift.keep()
        if following.value, !endHeld, height == geometry.value.height, height > visible + Self.atBottom,
            offset < geometry.value.offset - 1, offset + visible < height - 3 * Self.atBottom
        {
            following.value = false
        }
        if !following.value, !gesturing.value, offset > geometry.value.offset + 1, offset + visible >= height - Self.atBottom {
            following.value = true
        }
        if following.value, !endHeld, height != geometry.value.height { proxy.scrollTo(Self.end, anchor: .bottom) }
        geometry.value = (height, offset)
    }
}

private struct AgentTabPrompt: View {
    let text: String
    @StateObject private var lines = Local(0)
    @StateObject private var expanded = Local(false)

    private var long: Bool { lines.value >= Layout.Timeline.collapseFrom }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !expanded.value && (lines.value == 0 || long) {
                MessageText(
                    text: text, lines: Layout.Timeline.collapsedLines, fade: Size.collapseFade * Zoom.shared.scale,
                    ground: PanelStyle.userBox.fill ?? Theme.surface, selectable: false,
                    click: long ? { expanded.value = true } : nil
                ) { lines.value = $0 }
            } else {
                Text(text)
                    .font(TextStyle.body)
                    .foregroundStyle(Theme.text)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if long {
                HStack {
                    Spacer(minLength: 0)
                    MessageToggle(expanded: expanded.value, title: "Show full prompt") { expanded.value.toggle() }
                        .storyID(StoryID.AgentTab.promptToggle)
                }
                .padding(.top, Space.messageToggle)
            }
        }
        .padding(Inset.userBox)
        .panel(.userBox)
        .storyID(StoryID.AgentTab.prompt)
    }
}

private struct CrumbLink: View {
    let chat: Chat
    let action: () -> Void
    @StateObject private var hovered = Local(false)

    var body: some View {
        Button(action: action) {
            HStack(spacing: Space.xs) {
                ChatLogo(chat: chat, size: Size.logoRow)
                Text(chat.title)
                    .font(TextStyle.label)
                    .foregroundStyle(hovered.value ? Theme.text : Theme.secondary)
                    .underline(hovered.value)
                    .lineLimit(1)
            }
        }
        .buttonStyle(.plain)
        .onHover { hovered.value = $0 }
        .tip("Back to the chat")
    }
}

extension StoryID.AgentTab {
    package static func chatLink(_ agent: String) -> StoryID { StoryID(.agentmap, "tabchat", key: agent) }
    package static func ancestor(_ agent: String, _ parent: String) -> StoryID { StoryID(.agentmap, "tabancestor", key: agent + "/" + parent) }
    package static func stop(_ agent: String) -> StoryID { StoryID(.agentmap, "tabstop", key: agent) }
    package static func back(_ agent: String) -> StoryID { StoryID(.agentmap, "tabback", key: agent) }
}
