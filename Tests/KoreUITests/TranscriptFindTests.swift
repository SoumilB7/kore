import Foundation
@testable import src
import Testing

@testable import KoreUI

/// ⌘F over a chat's transcript (VS Code's find widget): the texts as rows show them at the
/// selection's paths; every match of the conversation, folded or above the window; Enter and
/// ⇧Enter round the matches; the toggles; a bad expression; the current match kept as the
/// transcript changes; and what hides a match opened on the way to it.
@MainActor
@Suite("Transcript find", .serialized)
struct TranscriptFindTests {
    init() { TranscriptFind.settle = .zero }

    /// Until the search on its way is taken (off the main actor; no clock).
    private func settle(_ find: TranscriptFind) async {
        for _ in 0..<5000 where find.searching { await Task.yield() }
        #expect(!find.searching)
    }

    /// Two turns: an answer, then a command whose output and answer hold "needle".
    private func script() -> Script {
        let script = Script()
        script.send("look at the Apples")
        script.start("t1")
        script.say("a1", "Apples are **apples**; pineapple isn't one.")
        script.on(.finalAnswer("a1"))
        script.finish("t1")
        script.send("now find it")
        script.start("t2")
        script.tool("x")
        script.done("x", "where the needle is")
        script.say("a2", "Found the needle.")
        script.on(.finalAnswer("a2"))
        script.finish("t2")
        script.store.drawNow()
        return script
    }

    @Test func answerTextsAreWhatTheirRowsShowAtTheSelectionsPaths() {
        let markdown = "# Title here\n\nA paragraph with **bold**.\n\n- one item\n- two `code`\n\n> quoted line\n\n```swift\nlet x = 1\n```\n\n| a | b |\n|---|---|\n| c | d |"
        let texts = FindIndex.texts(FindSource(entry: UUID(), kind: .answer(markdown, done: true), signature: 0))
        let blocks = MarkdownParser.parse(Substring(markdown), base: 0, zoom: 1)
        #expect(texts.count == 10, "\(texts)")
        for text in texts { #expect(SelectionCopy.shown(blocks, text.path[...]) == text.text, "\(text.path)") }
        #expect(texts.map(\.text).contains("A paragraph with bold."))
        #expect(texts.contains { $0.path.count == 3 && $0.text == "d" })
        // Streaming: an open last block isn't shown yet, so it isn't searched.
        let open = FindIndex.texts(FindSource(entry: UUID(), kind: .answer("Done part.\n\nStill comi", done: false), signature: 0))
        #expect(open.map(\.text) == ["Done part."])
    }

    @Test func caseWholeWordAndRegexAsVSCode() throws {
        let texts = [(entry: UUID(), texts: [FindText(path: [0], text: "Apples are apples; pineapple isn't one.")])]
        func count(_ query: FindQuery) throws -> Int {
            guard case .success(let expression)? = query.expression() else { return -1 }
            return FindIndex.search(texts, expression, cap: 100).hits.count
        }
        #expect(try count(FindQuery(text: "apple")) == 3)
        #expect(try count(FindQuery(text: "apple", caseSensitive: true)) == 2)
        #expect(try count(FindQuery(text: "apples", wholeWord: true)) == 2)
        #expect(try count(FindQuery(text: "app.e", regex: true)) == 3)
        #expect(try count(FindQuery(text: "app.e")) == 0)
        guard case .failure(let error)? = FindQuery(text: "(", regex: true).expression() else { Issue.record("compiled"); return }
        #expect(error.message == "Invalid regular expression")
        #expect(FindQuery(text: "").expression() == nil)
        let capped = FindIndex.search(texts, try #require(try? NSRegularExpression(pattern: "e")), cap: 3)
        #expect(capped.hits.count == 3 && capped.capped)
    }

    /// Every match of the conversation, the folded turn's command output too; Enter and ⇧Enter
    /// go round; going to the output opens its turn's fold and its box.
    @Test func findsEverythingAndOpensWhatHidesTheMatch() async throws {
        let script = script()
        let find = script.store.find
        find.open()
        find.query = "needle"
        await settle(find)
        #expect(find.hits.count == 2 && find.countLabel == "1 of 2", "\(find.countLabel)")
        let command = try #require(script.store.entries.first { $0.toolId == "x" })
        #expect(find.hits[0].entry == command.id && find.hits[0].path == [0])
        // Going to it (the first) opened its turn's fold and its IN / OUT box.
        guard case .tool(_, true)? = script.store.findRow(command.id)?.row else {
            Issue.record("box not open: \(String(describing: script.store.findRow(command.id)?.row))")
            return
        }
        find.next()
        #expect(find.countLabel == "2 of 2")
        find.next()
        #expect(find.countLabel == "1 of 2")
        find.previous()
        #expect(find.countLabel == "2 of 2")
        // The current one's row has it as current; the other's as a plain match.
        #expect(find.marks(find.hits[1].entry).current?.range == find.hits[1].range)
        #expect(find.marks(command.id).current == nil && find.marks(command.id).ranges[[0]]?.count == 1)
    }

    @Test func togglesBadExpressionsAndTheEmptyQuery() async {
        let script = script()
        let find = script.store.find
        find.open()
        find.query = "Apples"
        await settle(find)
        // The message and the answer's two.
        #expect(find.hits.count == 3)
        find.caseSensitive = true
        await settle(find)
        #expect(find.hits.count == 2)
        find.caseSensitive = false
        find.wholeWord = true
        find.query = "apple"
        await settle(find)
        #expect(find.countLabel == "No results")
        find.wholeWord = false
        find.regex = true
        find.query = "("
        await settle(find)
        #expect(find.countLabel == "No results" && find.invalidMessage == "Invalid regular expression")
        find.query = "pine.pple"
        await settle(find)
        #expect(find.hits.count == 1 && find.invalidMessage == nil)
        find.query = ""
        await settle(find)
        #expect(find.countLabel == "" && find.hits.isEmpty)
    }

    /// Closed: no fills, the composer has the keys; opened again: the same query and toggles.
    @Test func closingClearsAndTheBarRemembers() async {
        let script = script()
        let find = script.store.find
        var closed = 0
        find.onClose = { closed += 1 }
        find.open()
        find.query = "needle"
        find.caseSensitive = true
        await settle(find)
        let entry = find.hits[0].entry
        #expect(!find.marks(entry).ranges.isEmpty)
        find.close()
        #expect(closed == 1 && find.marks(entry).ranges.isEmpty && find.countLabel == "No results")
        find.open()
        await settle(find)
        #expect(find.query == "needle" && find.caseSensitive && find.hits.count == 2)
        // ⌘F with one line selected takes it; one of many lines doesn't.
        find.open(selected: "found")
        #expect(find.query == "found")
        find.open(selected: "two\nlines")
        #expect(find.query == "found")
    }

    /// A reply streaming in: searched again as it settles, the current match kept, and only the
    /// changed entry read again.
    @Test func aStreamingReplyIsSearchedAgainKeepingTheCurrentMatch() async {
        let script = script()
        let find = script.store.find
        find.open()
        find.query = "needle"
        await settle(find)
        find.next()
        let current = find.currentHit
        script.send("more")
        script.start("t3")
        script.say("a3", "Another needle, and one more needle.\n\nStill writ")
        script.store.drawNow()
        for _ in 0..<5000 where find.hits.count < 4 { await Task.yield() }
        await settle(find)
        #expect(find.hits.count == 4 && find.currentHit == current, "\(find.countLabel)")
    }

    /// A search on its way when ⌘G goes on (the transcript changed): its answer keeps the match
    /// gone to, not the one current as it set out.
    @Test func aGoOnWhileASearchRunsStays() async {
        let script = script()
        let find = script.store.find
        find.open()
        find.query = "needle"
        await settle(find)
        #expect(find.countLabel == "1 of 2")
        find.searchSoon(reveal: false)
        find.next()
        await settle(find)
        #expect(find.countLabel == "2 of 2")
    }

    /// A long chat opens on its last turns: a match above them moves the window up to it.
    @Test func aMatchAboveTheWindowMovesTheWindowToIt() async throws {
        let store = TranscriptStore()
        var events: [ChatEvent] = []
        for n in 1...14 {
            events += [
                .userMessage(text: "message \(n)", attachments: [], id: nil), .turnStarted("t\(n)", origin: .user, at: Date()),
                .text("a\(n)", .answer, n == 2 ? "the rare word" : "answer \(n)"), .finalAnswer("a\(n)"),
                .turnFinished("t\(n)", .completed, duration: .seconds(1)),
            ]
        }
        store.apply(.replayed(events))
        store.drawNow()
        #expect(store.hiddenTurns > 0)
        let rare = try #require(store.entries.first { $0.text == "the rare word" })
        #expect(store.findRow(rare.id) == nil)
        let find = store.find
        find.open()
        find.query = "rare"
        await settle(find)
        #expect(find.hits.count == 1)
        #expect(store.findRow(rare.id) != nil && store.hiddenTurns == 1)
    }
}
