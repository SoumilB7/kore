import src
import SwiftUI

struct PermissionCard: View {
    let approval: Approval
    var asker: (index: Int, name: String)?
    var folder: URL?
    var corners: Color?
    var settings: (label: String, run: () -> Void)?
    let decide: (Decision) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Space.lg) {
            HStack(alignment: .firstTextBaseline, spacing: Space.sm) {
                if let asker {
                    AgentAvatar(index: asker.index, name: asker.name, place: .approval)
                        .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + 4 }
                    Text(asker.name)
                        .font(TextStyle.title)
                        .foregroundStyle(AgentAvatar.hue(asker.index))
                        .lineLimit(1)
                }
                Text(approval.title)
                    .font(TextStyle.title)
                    .foregroundStyle(Theme.text)
            }
            if let detail = approval.detail {
                Text(detail)
                    .font(TextStyle.label)
                    .foregroundStyle(Theme.secondary)
            }
            if !approval.changes.isEmpty {
                ForEach(approval.changes) { change in
                    DiffView(change: change, folder: folder, style: .well, maxHeight: Size.diffInlineMax)
                }
            } else if let body = approval.body {
                Text(body)
                    .font(TextStyle.code)
                    .foregroundStyle(Theme.text)
                    .textSelection(.enabled)
                    .lineLimit(6)
                    .padding(Inset.well)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .panel(.well)
            }
            AdaptiveButtons {
                Button(approval.denyLabel) { decide(.deny) }
                    .buttonStyle(SubtleButtonStyle())
                    .storyID(StoryID.Approval.card(approval.id).part(.deny))
                if approval.canAlwaysAllow, approval.autoStop {
                    Button("Always allow") { decide(.allowAlways) }
                        .buttonStyle(SubtleButtonStyle())
                        .tip(approval.alwaysHelp)
                        .storyID(StoryID.Approval.card(approval.id).part(.always))
                } else if approval.canAlwaysAllow, !approval.autoStop {
                    Button("Always allow") { decide(.allowAlways) }
                        .buttonStyle(SubtleButtonStyle())
                        .tip(approval.alwaysHelp)
                        .storyID(StoryID.Approval.card(approval.id).part(.always))
                } else if let note = approval.alwaysAllowNote {
                    Button("Always allow") {}
                        .buttonStyle(SubtleButtonStyle())
                        .disabled(true)
                        .tip(note)
                        .storyID(StoryID.Approval.card(approval.id).part(.always))
                }
                if !(approval.autoStop && approval.allowNote != nil) {
                    Button(approval.autoStop ? "Run once" : "Allow") { decide(.allow) }
                        .buttonStyle(SubtleButtonStyle(prominent: true))
                        .disabled(approval.allowNote != nil)
                        .tip(approval.allowNote ?? "")
                        .storyID(StoryID.Approval.card(approval.id).part(.allow))
                }
            }
            if let settings {
                Button(settings.label, action: settings.run)
                    .buttonStyle(.plain)
                    .font(TextStyle.label)
                    .foregroundStyle(Theme.secondary)
                    .storyID(StoryID.Approval.card(approval.id).part(.settings))
            }
        }
        .padding(Inset.card)
        .panel(.card)
        .cornerMarks(corners, radius: Radius.card)
    }
}

struct PlanApprovalCard: View {
    let plan: String
    var id = ""
    let decide: (Decision) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: Space.lg) {
            Text("Ready to code?")
                .font(TextStyle.title)
                .foregroundStyle(Theme.text)
            ScrollView {
                Text(planMarkdown(plan))
                    .font(TextStyle.body)
                    .foregroundStyle(Theme.text)
                    .lineSpacing(TextStyle.leading)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(Inset.well)
            }
            .frame(maxHeight: Size.planScrollMax)
            .fixedSize(horizontal: false, vertical: true)
            .panel(.well)
            AdaptiveButtons {
                Button(CardLabels.Plan.keepPlanning) { decide(.keepPlanning) }
                    .buttonStyle(SubtleButtonStyle())
                    .storyID(StoryID.Approval.card(id).part(.keepplanning))
                Button(CardLabels.Plan.approve) { decide(.approvePlan(autoAcceptEdits: false)) }
                    .buttonStyle(SubtleButtonStyle())
                    .storyID(StoryID.Approval.card(id).part(.approveplan))
                Button(CardLabels.Plan.autoAccept) { decide(.approvePlan(autoAcceptEdits: true)) }
                    .buttonStyle(SubtleButtonStyle(prominent: true))
                    .storyID(StoryID.Approval.card(id).part(.autoaccept))
            }
        }
        .padding(Inset.card)
        .panel(.card)
        .cornerMarks(Rung.plan.color, radius: Radius.card)
    }
}

struct ImplementPlanCard: View {
    let implement: () -> Void
    let stay: () -> Void

    private var title: some View {
        Text(CardLabels.Implement.title)
            .font(TextStyle.title)
            .foregroundStyle(Theme.text)
    }

    @ViewBuilder private var buttons: some View {
        Button(CardLabels.Implement.stay, action: stay)
            .buttonStyle(SubtleButtonStyle())
            .storyID(StoryID.Approval.implementPlan.part(.keepplanning))
        Button(CardLabels.Implement.implement, action: implement)
            .buttonStyle(SubtleButtonStyle(prominent: true))
            .storyID(StoryID.Approval.implementPlan.part(.allow))
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: Space.md) {
                title
                Spacer(minLength: Space.md)
                buttons
            }
            VStack(alignment: .leading, spacing: Space.lg) {
                title
                AdaptiveButtons { buttons }
            }
        }
        .padding(Inset.card)
        .panel(.card)
        .cornerMarks(Rung.plan.color, radius: Radius.card)
    }
}

extension StoryID.Approval {
    package static let implementPlan = StoryID(.approval, "implement")
}
