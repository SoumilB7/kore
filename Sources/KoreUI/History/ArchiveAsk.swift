import Foundation

extension Workspace {
    static var archiveAsk: (String) async -> Bool = { title in
        let answer = await KoreAsk.shared.ask(AskQuestion(
            title: "Archive “\(title)”?", detail: "It's working; archiving stops it.",
            choices: [AskChoice("Cancel", .cancel), AskChoice("Archive", .accent)], preferred: 1, key: "archive-working"))
        return answer.choice == 1
    }
}
