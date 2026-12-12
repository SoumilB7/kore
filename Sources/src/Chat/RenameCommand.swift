import Foundation

extension SlashCommand {
    package static let rename = SlashCommand(name: "rename", description: "Rename this chat", hint: "<name>", kind: .command)
    package static let renameUsage = "Usage: /rename <name>"

    package static func withRename(_ list: [SlashCommand]) -> [SlashCommand] {
        list.contains { $0.name == rename.name } ? list : list + [rename]
    }

    package static let maxTitle = 200

    package static func renameArgument(_ text: String) -> String? {
        let command = "/rename"
        guard text.hasPrefix(command) else { return nil }
        var rest = text.dropFirst(command.count)
        while rest.hasPrefix(command) { rest = rest.dropFirst(command.count) }
        guard rest.first.map(\.isWhitespace) ?? true else { return nil }
        let name = rest.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " ")
        return String(name.prefix(maxTitle)).trimmingCharacters(in: .whitespaces)
    }
}

extension ProviderDescriptor {
    package var renames: Bool { commands.contains { $0.name == SlashCommand.rename.name } }
}
