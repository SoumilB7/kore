import SwiftUI

struct StayAwakeButton: View {
    let awake: StayAwake
    let size: CGFloat
    @StateObject private var hovered = Local(false)

    var body: some View {
        let state = awake.state
        let line = awake.line
        Button {
            awake.toggle()
        } label: {
            let look = StayAwakeLook(state)
            Image(systemName: look.symbol)
                .font(Chrome.bodyMedium)
                .foregroundStyle(hovered.value ? Theme.text : look.tone.color)
                .frame(width: size, height: size)
                .background(hovered.value ? Theme.surface : .clear, in: RoundedRectangle(cornerRadius: Radius.control))
                .overlay(alignment: .topTrailing) {
                    if look.point {
                        Circle().fill(Theme.warning).frame(width: Size.statusPoint, height: Size.statusPoint)
                            .padding(Size.statusPointInset)
                    }
                }
                .contentShape(RoundedRectangle(cornerRadius: Radius.control))
        }
        .buttonStyle(.plain)
        .onHover { hovered.value = $0 }
        .tip(line)
        .koreContextMenu("stay-awake") { StayAwakeModes(awake: awake).items }
        .accessibilityLabel(Text("Stay awake"))
        .accessibilityValue(Text(line))
        .background {
            ForEach(StayAwake.Mode.allCases) { mode in
                Color.clear.storyAction(StoryID.Titlebar.awakeMode(mode.id)) { awake.choose(mode) }
            }
            Color.clear.storyAction(StoryID.Titlebar.awakeMode("off")) { awake.turnOff() }
        }
    }
}

struct StayAwakeLook: Equatable {
    enum Tone: Equatable {
        case tertiary, secondary

        var color: Color { self == .tertiary ? Theme.tertiary : Theme.secondary }
    }

    let symbol: String
    let tone: Tone
    var point = false

    init(symbol: String, tone: Tone, point: Bool = false) {
        self.symbol = symbol
        self.tone = tone
        self.point = point
    }

    init(_ state: StayAwake.State) {
        switch state {
        case .off: (symbol, tone) = ("cup.and.saucer", .tertiary)
        case .waiting: (symbol, tone) = ("cup.and.saucer.fill", .secondary)
        case .holding: (symbol, tone) = ("cup.and.heat.waves", .secondary)
        case .paused: (symbol, tone, point) = ("cup.and.saucer", .tertiary, true)
        }
    }
}

@MainActor struct StayAwakeModes {
    let awake: StayAwake
    var items: [OptionItem] {
        StayAwake.Mode.allCases.map { mode in
            let current = awake.isOn && awake.mode == mode
            let left = current && mode.length != nil ? awake.timeLeft.map { " · " + $0 } ?? "" : ""
            return OptionItem(mode.title + left, checked: current) { awake.choose(mode) }
        } + [.rule, OptionItem("Turn Off", enabled: awake.isOn) { awake.turnOff() }]
    }
}

struct StayAwakeCommands: View {
    var body: some View {
        if let awake = StayAwake.current {
            Divider()
            Toggle("Stay Awake", isOn: Binding(get: { awake.isOn }, set: { _ in awake.toggle() }))
                .keyboardShortcut("a", modifiers: [.command, .option])
            Menu("Stay Awake Mode") {
                ForEach(StayAwake.Mode.allCases) { mode in
                    Toggle(mode.title, isOn: Binding(get: { awake.isOn && awake.mode == mode }, set: { _ in awake.choose(mode) }))
                }
            }
        }
    }
}
