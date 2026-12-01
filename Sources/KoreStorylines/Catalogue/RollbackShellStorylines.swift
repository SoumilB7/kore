import Foundation
import KoreCore
import KoreUI
import src

/// A live Claude chat starts a background shell (`run_in_background`), then the owner rolls back
/// past the message that started it: the shell ends as the rollback does, before the CLI starts
/// again at the cut, and nothing of it is left running (`ps`).
final class RollbackEndsBackgroundShell: Storyline {
    override class var tags: Set<Tag> { [.live] }
    override class var variants: [Variant] { [.claude] }

    /// The run's own `sleep` (its length tells it apart from any other).
    private let seconds = 300 + Int.random(in: 11..<99)

    /// Its pids, as `ps` lists them now.
    private static func running(_ seconds: Int) -> [String] {
        let ps = Process()
        ps.executableURL = URL(fileURLWithPath: "/bin/ps")
        ps.arguments = ["-axwwo", "pid=,command="]
        let out = Pipe()
        ps.standardOutput = out
        ps.standardError = FileHandle.nullDevice
        guard (try? ps.run()) != nil else { return [] }
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        ps.waitUntilExit()
        return text.split(separator: "\n").filter { $0.hasSuffix("sleep \(seconds)") }.map { String($0.split(separator: " ").first ?? "") }
    }

    override func steps() -> [any Step] {
        let seconds = seconds
        let first = "Reply with only the word one."
        return [
            OpenFolder(), StartChat(),
            // The first message has nothing before it to roll back to: the shell starts in the second.
            Send(first), TurnFinished(1),
            Send("Use the Bash tool with run_in_background set to true to run exactly: sleep \(seconds). Then reply with only the word started."),
            AllowUntilTurn(2),
            Expect("its background sleep running", timeout: .seconds(30), found: { _ in "\(Self.running(seconds))" }) { _ in !Self.running(seconds).isEmpty },
            Press(Locator.userMessage(2).action(.rollback)),
            Press(Locator.userMessage(2).action(.rollback)),
            Expect.rows("only the first message left") { rows in rows.filter { $0.kind == "user" }.map(\.text) == [first] },
            // Gone with the rollback, not seconds later as the old CLI's tree is swept.
            Expect("no sleep left running", timeout: .seconds(2), found: { _ in "\(Self.running(seconds))" }) { _ in Self.running(seconds).isEmpty },
            Do("nothing left behind") { _ in
                for pid in Self.running(seconds) { if let pid = pid_t(pid) { kill(pid, SIGKILL) } }
            },
        ]
    }
}

/// Allows each card the chat raises until its `n`th turn ends.
struct AllowUntilTurn: Step {
    let n: Int
    var label: String { "allow each card until turn \(n) ends" }
    var timeout: Duration? { .seconds(180) }

    init(_ n: Int) { self.n = n }

    @MainActor func run(_ story: StoryContext) async throws {
        let chat = try story.activeChat()
        while true {
            let next: Approval? = try await story.wait("a card or turn \(n)'s end", timeout: .seconds(180)) {
                if let card = chat.pendingApprovals.first { return .some(card) }
                let ended = story.chatEvents(chat).filter { if case .turnFinished = $0 { true } else { false } }.count >= n
                return ended ? .some(nil) : nil
            }
            guard let card = next else { return }
            chat.storyAnswer(card, .allow)
            try await story.until("the card to go") { !chat.pendingApprovals.contains { $0.id == card.id } }
        }
    }
}
