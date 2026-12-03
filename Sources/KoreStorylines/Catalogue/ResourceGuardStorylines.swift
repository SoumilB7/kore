import Foundation
import KoreCore
import KoreUI
import src

/// Kore's resource guard (scratch/resource-guard/PROPOSAL.md) on a made-up Mac about to run out of
/// memory: the chat's model download (`python3 train.py`) grows 1.5 GB a minute while swap's room
/// on the disk falls as fast. The guard ends that command's tree (recorded, never signalled), the
/// turn stops, the chat says why in one ⚠ line, its tab shows ⚠ with "Stopped to keep the Mac
/// running", and the next message carries one line telling the model, so it doesn't run it again.
final class ResourceGuardStops: ChatStoryline {
    override class var tags: Set<Tag> { [.chat] }
    override class var script: CLIScript {
        let work: [Beat] = [.startTurn, .wait(.release)] + Beat.answer("Downloading the weights.") + [.finishTurn(.completed)]
        return CLIScript(turns: [work, CLIScript.reply("A smaller batch, then.")])
    }

    static let line = "⚠ Kore stopped `python3 train.py`"

    override func steps() -> [any Step] {
        let system = MadeUpGuardSystem(rootPID: 990_601)
        let warning = Locator("the chat tab's ⚠") { app in
            guard let tab = app.workspace?.activeTab else { return .failure(LocatorMiss("no tab", pending: true)) }
            return .success(StoryID.Tabs.tab(tab.id).part(.stoppedForResources))
        }
        let log = { (story: StoryContext) in try story.scriptedBackend().log }
        return super.steps() + [
            Send("Fetch the 2.7B weights and train"),
            WaitForEvent("the turn at work in the CLI") { if case .turnStarted = $0 { true } else { false } },
            Expect("the turn at work") { try $0.activeChat().isRunning },
            Do("the guard, on a Mac running out of memory, for 4 minutes") { story in
                let chat = try story.activeChat()
                GuardRoots.shared.register(system.root.pid, start: system.root.start, owner: .chat(chat.id.uuidString))
                let guardian = ResourceGuardApp(system: system, ram: 16 << 30, reportOnly: false)
                for at in stride(from: 0.0, through: 240, by: 2) { guardian.decide(system.reading(at: at), processes: system.processes()) }
                GuardRoots.shared.ended(system.root.pid)
            },
            Expect("the download's command ended, nothing else", found: { _ in "\(system.ended.map(\.pid))" }) { _ in
                Set(system.ended.map(\.pid)) == [system.shell.pid, system.runaway.pid]
            },
            Expect("the turn stopped") { story in !(try story.activeChat().isRunning) },
            Expect.rows("one ⚠ line naming the command and why") { rows in
                let said = rows.filter { $0.text.hasPrefix(Self.line) }
                return said.count == 1 && said[0].text.contains("the Mac was minutes from running out of memory")
            },
            ExpectElement(warning, .visible),
            Expect("the tab's tip", found: { story in (try? story.activeChat()).flatMap(TabStopTip.of) }) { story in
                TabStopTip.of(try story.activeChat()) == GuardLines.tabTip
            },
            Rest(milliseconds: 300),
            Snapshot("resource-guard-stop"),
            Send("Try a smaller batch"),
            TurnFinished(2),
            Expect("the turn was interrupted, and the model told once, with the next message", found: { try? "\(log($0))" }) { story in
                let log = try log(story)
                guard log.contains(.interrupt) else { return false }
                let notes = log.enumerated().filter { if case .note(let n) = $0.element { n.hasPrefix("Kore stopped `python3 train.py`") } else { false } }
                guard notes.count == 1, let sent = log.firstIndex(of: .send("Try a smaller batch")) else { return false }
                return notes[0].offset < sent
            },
            ExpectElement(warning, .absent),
        ]
    }
}
