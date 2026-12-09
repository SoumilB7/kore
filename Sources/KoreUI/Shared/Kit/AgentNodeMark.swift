import SwiftUI

struct AgentNodeMark: View {
    enum Kind: Equatable {
        case root
        case agent(index: Int, status: AgentAvatar.Status, waiting: Bool)
    }

    let kind: Kind
    var radius = Layout.AgentMap.nodeRadius
    var background = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let d = 2 * radius
        mark(CGRect(x: 0, y: 0, width: d, height: d))
            .frame(width: d, height: d)
            .compositingGroup()
            .opacity(status == .stopped ? 0.35 : 1)
            .overlay { if status == .running { ring } }
            .overlay(alignment: .topTrailing) { if waiting { point(Theme.warning) } }
    }

    private func mark(_ box: CGRect) -> some View {
        let border = Stroke.emphasis
        return ZStack {
            switch kind {
            case .root:
                Circle().path(in: box).fill(Theme.background)
                Circle().path(in: box.insetBy(dx: border / 2, dy: border / 2)).stroke(Theme.secondary, lineWidth: border)
                let dot = radius * 0.64
                Circle().path(in: CGRect(x: box.midX - dot / 2, y: box.midY - dot / 2, width: dot, height: dot)).fill(Theme.secondary)
            case let .agent(index, _, _):
                let shape = AgentShape(rawValue: index % AgentShape.allCases.count)!
                let side = radius * Self.shapeShare
                let inner = CGRect(x: box.midX - side / 2, y: box.midY - side / 2, width: side, height: side)
                let paths = AgentShapeView.paths(shape, in: inner)
                ForEach(paths.indices, id: \.self) { paths[$0].fill(Theme.agentMark) }
            }
        }
    }

    static let shapeShare: CGFloat = 1.2

    private var status: AgentAvatar.Status? {
        if case let .agent(_, status, _) = kind { status } else { nil }
    }

    private var waiting: Bool {
        if case let .agent(_, _, waiting) = kind { waiting } else { false }
    }

    private var ring: some View {
        let size = 2 * (radius + Layout.AgentMap.gap)
        let dash: [CGFloat] = background ? Stroke.backgroundDash : []
        return ZStack {
            Circle().stroke(Theme.border, style: StrokeStyle(lineWidth: Stroke.emphasis, dash: dash))
            if reduceMotion {
                Circle().stroke(Theme.agentArc, style: StrokeStyle(lineWidth: Stroke.emphasis, dash: dash))
            } else {
                SpinningArc()
            }
        }
        .frame(width: size, height: size)
    }

    private func point(_ color: Color) -> some View {
        Circle()
            .fill(color)
            .frame(width: Size.avatarPoint, height: Size.avatarPoint)
            .overlay(Circle().strokeBorder(Theme.background, lineWidth: Size.avatarCutout).padding(-Size.avatarCutout))
            .offset(x: Size.avatarCutout, y: -Size.avatarCutout)
    }
}
