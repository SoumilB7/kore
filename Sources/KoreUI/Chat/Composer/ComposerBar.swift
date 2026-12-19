import src
import SwiftUI

struct ComposerBar: View {
    let chat: Chat
    let attach: () -> Void
    let slash: () -> Void
    var reminder: ReminderButton? = nil
    var slashFrame: (CGRect) -> Void = { _ in }
    @StateObject private var plusHovered = Local(false)
    @StateObject private var slashHovered = Local(false)

    var body: some View {
        HStack(spacing: Space.xxl) {
            HStack(spacing: 0) {
                if let reminder { reminder }
                Button(action: attach) {
                    Image(systemName: "plus")
                        .font(Glyph.attach)
                        .foregroundStyle(plusHovered.value ? Theme.text : Theme.secondary)
                        .hitBox()
                }
                .buttonStyle(.plain)
                .onHover { hovering in
                    plusHovered.value = hovering
                    guard hovering else { return }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [plusHovered] in
                        MainActor.assumeIsolated { if plusHovered.value { AttachPanel.warm() } }
                    }
                }
                .tip("Attach")
                .accessibilityLabel(Text("Attach files"))
                .storyID(StoryID.Composer.attach)

                Button(action: slash) {
                    let color = slashHovered.value ? Theme.text : Theme.secondary
                    SlashMark()
                        .stroke(color, style: StrokeStyle(lineWidth: Size.slashLine, lineCap: .round))
                        .frame(width: Size.slashGlyph, height: Size.slashGlyph)
                        .overlay(RoundedRectangle(cornerRadius: Radius.glyph).stroke(color, lineWidth: Size.slashStroke))
                        .hitBox()
                }
                .buttonStyle(.plain)
                .onHover { slashHovered.value = $0 }
                .tip("Slash commands")
                .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { slashFrame($0) }
                .storyID(StoryID.Composer.slash)
            }
            .padding(.horizontal, -Space.sm)

            if chat.showsContext {
                ContextWheel(chat: chat)
                    .storyID(StoryID.Composer.context)
                    .padding(.horizontal, -Space.sm)
            }

            ViewThatFits(in: .horizontal) {
                controls(.full)
                controls(.noEffort)
                controls(.iconsOnly)
                controls(.minimal)
            }

            HStack(spacing: 0) {
                ResetSendButton(chat: chat)
                sendButton
            }
        }
        .padding(Inset.composerBar)
    }

    private enum Density { case full, noEffort, iconsOnly, minimal }

    private func controls(_ density: Density) -> some View {
        HStack(spacing: Space.xxl) {
            if !chat.controls.models.isEmpty && density != .minimal {
                ModelMenu(chat: chat, showEffort: density == .full)
                    .storyID(StoryID.Composer.model, press: { chat.togglePicker(.model) })
            }
            Spacer(minLength: 0)
            if let remote = chat.controls.remote {
                RemoteChip(remote: remote, cli: chat.provider.id) { chat.setRemoteControl(false) }
                    .storyID(StoryID.Composer.remote, press: { chat.setRemoteControl(false) })
            }
            if !chat.services.onBox { UsageCueMark(provider: chat.provider.id) }
            if let plan = chat.provider.planToggle, chat.controls.planMode {
                PlanChip(mode: plan) { chat.setPlanMode(false) }
            }
            ModeMenu(chat: chat, showLabel: density == .full || density == .noEffort)
                .storyID(StoryID.Composer.mode, press: { chat.togglePicker(.mode) })
        }
    }

    private var sendButton: some View {
        let stops = chat.isBusy && !(chat.context.compacting && chat.canSend)
        let off = !stops && !chat.canSend
        return Button {
            if stops { chat.stop() } else { PendingRenders.after(chat) { chat.send() } }
        } label: {
            Image(systemName: stops ? "stop.fill" : "arrow.up")
                .font(Glyph.send)
                .foregroundStyle(off ? Theme.sendOffGlyph : Theme.background)
                .frame(width: Size.iconButton, height: Size.iconButton)
                .background(off ? Theme.sendOff : Theme.text, in: RoundedRectangle(cornerRadius: Radius.chip))
        }
        .buttonStyle(.plain)
        .disabled(off)
        .tip(stops ? "Stop (Esc)" : "Send (↩) · queue for after its work (⌘↩)")
        .accessibilityLabel(Text(stops ? "Stop" : "Send"))
        .storyID(stops ? StoryID.Composer.stop : StoryID.Composer.send)
    }
}

struct ModelMenu: View {
    let chat: Chat
    var showEffort = true

    var body: some View {
        let open = chat.picker.open == .model
        Button {
            chat.togglePicker(.model)
        } label: {
            HStack(spacing: Space.sm) {
                Text(chat.controls.modelLabel)
                    .font(TextStyle.labelMedium)
                    .foregroundStyle(Theme.text)
                    .lineLimit(1)
                if showEffort, let effort = chat.controls.effortLabel {
                    Text(effort)
                        .font(TextStyle.label)
                        .foregroundStyle(Theme.secondary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, Space.lg)
            .padding(.vertical, Space.xs)
            .background(open ? Theme.surfaceRaised : Theme.surfaceHover, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { chat.picker.chips[.model] = $0 }
        .tip(showEffort ? "" : chat.controls.effortLabel.map { "\(chat.controls.modelLabel) · \($0)" } ?? "")
    }
}

struct ModeMenu: View {
    let chat: Chat
    var showLabel = true
    @StateObject private var flash = Local(0.0)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let mode = chat.provider.planToggle != nil ? chat.controls.permissionsMode : chat.controls.activeMode
        let open = chat.picker.open == .mode
        Button {
            chat.togglePicker(.mode)
        } label: {
            ZStack {
                Text(verbatim: " ").font(TextStyle.labelMedium).hidden()
                HStack(spacing: Space.xs) {
                    ModeIcon(mode: mode).frame(height: 0) // lint:allow takes no height, drawn over it
                    if showLabel {
                        Text(mode.label).font(mode.tint == nil ? TextStyle.label : TextStyle.labelMedium).lineLimit(1)
                    }
                }
            }
            .foregroundStyle(mode.tint ?? (open ? Theme.text : Theme.secondary))
            .padding(.horizontal, Space.lg)
            .padding(.vertical, Space.xs)
            .background {
                ZStack {
                    Capsule().fill(open ? Theme.surfaceRaised : Theme.surfaceHover)
                    Capsule().fill(Theme.modeFlash(mode.rung).opacity(flash.value))
                }
            }
            .padding(.horizontal, -Space.xs)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .fixedSize()
        .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { chat.picker.chips[.mode] = $0 }
        .tip(chat.controls.changedBy.map { "Changed by \($0)" } ?? "Mode (⇧Tab)")
        .onChange(of: AgentChange(chat: chat.id, seq: chat.controls.agentChangeSeq)) { old, new in
            guard !reduceMotion, old.chat == new.chat else { return }
            flash.value = 1
            DispatchQueue.main.async { withAnimation(Motion.modeFlash) { flash.value = 0 } }
        }
    }

    private struct AgentChange: Equatable {
        let chat: UUID
        let seq: Int
    }
}

struct SlashMark: Shape {
    func path(in rect: CGRect) -> Path {
        Path { path in
            path.move(to: CGPoint(x: rect.minX + rect.width * 0.62, y: rect.minY + rect.height * 0.27))
            path.addLine(to: CGPoint(x: rect.minX + rect.width * 0.38, y: rect.minY + rect.height * 0.73))
        }
    }
}

extension View {
    fileprivate func hitBox() -> some View {
        frame(width: Size.iconButton, height: Size.iconButton).contentShape(Rectangle())
    }
}
