import src
import SwiftUI

struct PlanAllowLine: View {
    let chat: Chat
    @StateObject private var hovered = Local(false)

    var body: some View {
        let on = chat.controls.planAllow
        let asking = chat.approvals.pending.contains { !$0.questions.isEmpty }
        Button { chat.setPlanAllow(!on) } label: {
            HStack(spacing: Space.sm) {
                Image(systemName: on ? "checkmark.circle.fill" : "circle")
                Text(on ? "Commands run as in Auto while planning" : "Let commands run as in Auto while planning")
            }
            .font(Chrome.label)
            .foregroundStyle(on ? (asking ? Theme.secondary : Theme.accent) : hovered.value ? Theme.text : Theme.tertiary)
            .padding(.horizontal, Space.sm)
            .frame(height: Size.importLine)
            .background(hovered.value ? Theme.toolHover : .clear, in: RoundedRectangle(cornerRadius: Radius.chip))
            .contentShape(RoundedRectangle(cornerRadius: Radius.chip))
        }
        .buttonStyle(.plain)
        .onHover { hovered.value = $0 }
        .tip("Allow commands in Plan")
        .storyID(StoryID.Composer.planAllow, press: { chat.setPlanAllow(!on) })
        .accessibilityLabel(Text("Allow commands while planning"))
        .accessibilityValue(Text(on ? "On" : "Off"))
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
