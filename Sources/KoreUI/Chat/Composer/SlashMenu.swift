import src
import SwiftUI

struct SlashMenu: View {
    let matches: [SlashCommand]
    let selected: Int
    let current: String?
    let select: (Int) -> Void
    let accept: (SlashCommand) -> Void

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(Array(matches.enumerated()), id: \.element.id) { index, command in
                        Button { accept(command) } label: { row(command, lit: index == selected) }
                        .buttonStyle(.plain)
                        .highlightRow(StoryID.Composer.command(command.name), lit: index == selected) { select(index) }
                        .tip(command.description)
                        .storyID(StoryID.Composer.command(command.name), press: { accept(command) })
                        .id(command.id)
                    }
                }
                .padding(Space.xs)
            }
            .onChange(of: selected) { if matches.indices.contains(selected) { proxy.scrollTo(matches[selected].id) } }
        }
        .frame(maxHeight: Size.slashMenuMax)
        .fixedSize(horizontal: false, vertical: true)
        .panel(.panel)
        .cornerMarks(Theme.cornerOption)
    }

    private func row(_ command: SlashCommand, lit: Bool) -> some View {
        HStack(spacing: Space.md) {
            Self.mark(command).frame(width: Size.slashGlyph)
            Text(command.kind == .kore ? command.label : command.name)
                .font(TextStyle.bodyMedium)
                .foregroundStyle(command.unavailable ? Theme.tertiary : Theme.text)
                .lineLimit(1)
                .layoutPriority(1)
            if command.name == current && command.kind == .command || command.on {
                Image(systemName: "checkmark").font(TextStyle.label).foregroundStyle(Theme.accent)
            }
            if !command.hint.isEmpty {
                Text(command.hint)
                    .font(TextStyle.label)
                    .foregroundStyle(Theme.tertiary)
                    .lineLimit(1)
            }
            Spacer(minLength: Space.xl)
            Text(command.summary)
                .font(TextStyle.label)
                .foregroundStyle(Theme.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(Inset.row)
        .hoverFill(lit, Theme.Row.selected(.surface))
        .contentShape(Rectangle())
    }

    @ViewBuilder private static func mark(_ command: SlashCommand) -> some View {
        switch command.kind {
        case .kore:
            if let glyph = command.glyph { Image(systemName: glyph).font(Glyph.rowIcon).foregroundStyle(Theme.secondary) }
        case .command:
            SlashMark()
                .stroke(Theme.secondary, style: StrokeStyle(lineWidth: Size.slashStroke, lineCap: .round))
                .frame(width: Size.sigilBox, height: Size.sigilBox)
                .overlay(RoundedRectangle(cornerRadius: Radius.glyph).stroke(Theme.secondary, lineWidth: Size.slashStroke))
        case .skill:
            Text("$").font(Glyph.sigil).foregroundStyle(Theme.secondary)
                .frame(width: Size.sigilBox, height: Size.sigilBox)
                .overlay(RoundedRectangle(cornerRadius: Radius.glyph).stroke(Theme.secondary, lineWidth: Size.slashStroke))
        }
    }
}

extension SlashCommand {
    static let usage = SlashCommand(name: "usage", description: "Plan limits", hint: "", kind: .kore, glyph: "chart.bar.fill")
    static let account = SlashCommand(
        name: "account", description: "Sign in, switch or sign out", hint: "", kind: .kore, glyph: "person")
    static let kore = [usage, account]
    private static let replaced: Set<String> = ["usage", "account", "login", "logout", "remote-control"]

    static func remote(on: Bool, unavailable: String?) -> SlashCommand {
        var command = SlashCommand(
            name: remoteName, description: unavailable ?? "Continue on your phone or web", hint: "",
            kind: .kore, glyph: "antenna.radiowaves.left.and.right")
        command.on = on
        command.unavailable = unavailable != nil
        return command
    }

    static let remoteName = "remote-control"

    var label: String {
        switch kind {
        case .command: "/\(name)"
        case .skill: "$\(name)"
        case .kore: title ?? (name.prefix(1).uppercased() + name.dropFirst()).replacingOccurrences(of: "-", with: " ")
        }
    }

    private var aliases: [String] {
        guard kind == .kore else { return [] }
        switch name {
        case Self.account.name: return ["login", "logout", "sign", "switch"]
        case Self.remoteName: return ["rc", "phone", "web", "mobile"]
        case Self.usage.name: return ["limits"]
        default: return []
        }
    }

    static func matches(
        _ commands: [SlashCommand], sigil: Character, query: String, remote: SlashCommand? = nil, link: [SlashCommand] = []
    ) -> [SlashCommand] {
        let own = kore + (remote.map { [$0] } ?? []) + link
        let listed =
            sigil == "$"
            ? commands.filter { $0.kind == .skill } : own + commands.filter { $0.kind == .skill || !replaced.contains($0.name) }
        if query.isEmpty { return listed }
        let leads = { (command: SlashCommand) in
            command.name.lowercased().hasPrefix(query) || command.aliases.contains { $0.hasPrefix(query) }
                || command.title?.lowercased().hasPrefix(query) == true
        }
        let hits = listed.filter { leads($0) || $0.name.lowercased().contains(query) || $0.title?.lowercased().contains(query) == true }
        return hits.filter(leads) + hits.filter { !leads($0) }
    }
}

struct CommandChip: View {
    let command: SlashCommand
    var selection: Color?
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            Text("/\(command.name)")
                .font(TextStyle.bodyMedium)
                .foregroundStyle(Theme.accent)
                .lineLimit(1)
                .padding(.horizontal, Space.sm)
                .background(selection ?? Theme.commandFill, in: RoundedRectangle(cornerRadius: Radius.chip))
                .hitTarget(Size.commandChipReach)
        }
        .buttonStyle(.plain)
        .hitTargetRoom(Size.commandChipReach)
        .tip(command.description)
        .storyID(StoryID.Composer.chip, press: { open() })
    }
}
