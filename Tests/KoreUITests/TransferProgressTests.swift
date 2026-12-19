import Foundation
import HostClient
import Testing

@testable import KoreUI

@MainActor
struct TransferProgressTests {
    @Test func whatItWaitsOnIsSaid() {
        let progress = TransferProgress()
        let id = progress.begin("Copying ChangeManagement to mybox", done: "Copied", total: 1000, peer: "mybox", shown: true)
        func line() -> String { TransferProgress.line(progress.items.first { $0.id == id }!) }
        progress.note(id, "Reading 23,699 files…")
        #expect(line().hasPrefix("Copying ChangeManagement to mybox · ") && line().hasSuffix(" · Reading 23,699 files…"))
        progress.note(id, PipeSlots.waitingLine(2))
        #expect(line().hasSuffix("· Waiting · 2 copies ahead"))
        progress.update(id, bytes: 300)
        #expect(progress.items.first { $0.id == id }?.note == nil)
        progress.waiting(id)
        progress.note(id, "mybox restarting")
        #expect(line().hasSuffix("· Paused · mybox restarting"))
        progress.running(id)
        #expect(line().hasPrefix("Resuming ChangeManagement to mybox…"))
        progress.update(id, bytes: 400)
        #expect(line().hasPrefix("Copying ChangeManagement to mybox · 400 bytes of "))
    }

    @Test func timeLeftIsSaidRoughly() {
        #expect(TransferProgress.left(remaining: 0, rate: 1000) == nil)
        #expect(TransferProgress.left(remaining: 1000, rate: 0) == nil)
        #expect(TransferProgress.left(remaining: 3_000, rate: 1_000) == "a few seconds left")
        #expect(TransferProgress.left(remaining: 42_000, rate: 1_000) == "40 s left")
        #expect(TransferProgress.left(remaining: 125_000, rate: 1_000) == "2 min left")
        #expect(TransferProgress.left(remaining: 9_000_000, rate: 1_000) == "2.5 h left")
    }

    @Test func theLineAndSeveralTogether() {
        let started = Date()
        var item = TransferProgress.Item(
            id: UUID(), title: "Copying 3 items to mybox", doneTitle: "Copied to mybox", place: nil, window: nil, sampled: started)
        #expect(TransferProgress.line(item) == "Copying 3 items to mybox…")
        item.total = 3_400_000_000
        item.bytes = 1_200_000_000
        item.rate = 10_000_000
        let line = TransferProgress.line(item)
        #expect(line == "Copying 3 items to mybox · 1.2 GB of 3.4 GB · 10 MB/s · 4 min left", "\(line)")
        #expect(line.hasSuffix("min left"))
        item.state = .done
        item.bytes = item.total
        #expect(TransferProgress.line(item) == "Copied to mybox · 3.4 GB")
        item.state = .failed("mybox can't be reached.")
        #expect(TransferProgress.line(item) == "Copying 3 items to mybox · mybox can't be reached.")
        var other = item
        other.state = .running
        other.total = 600_000_000
        other.bytes = 0
        item.state = .running
        item.bytes = 1_520_000_000
        item.total = 3_400_000_000
        #expect(TransferProgress.stacked([item, other]) == "2 transfers · 38%")
    }

    @Test func nothingYetIsZeroKBAndTheSpeedIsSaid() {
        #expect(TransferProgress.size(0) == "0 KB")
        #expect(TransferProgress.size(458_200_000) == "458 MB")
        #expect(TransferProgress.speed(210_000) == "210 KB/s")
        var item = TransferProgress.Item(
            id: UUID(), title: "Copying Saarthi to mybox", doneTitle: "Copied to mybox", place: nil, window: nil, sampled: Date())
        item.total = 458_200_000
        #expect(TransferProgress.line(item) == "Copying Saarthi to mybox · 0 KB of 458 MB")
        item.bytes = 42_000_000
        item.rate = 210_000
        #expect(TransferProgress.line(item) == "Copying Saarthi to mybox · 42 MB of 458 MB · 210 KB/s · 33 min left")
    }

    @Test func measuredBytesDriveTheRateAndAStallSaysWhatItWaitsOn() async throws {
        let progress = TransferProgress()
        var clock = Date(timeIntervalSince1970: 1_000)
        progress.now = { clock }
        progress.stallCheck = .seconds(3600)
        let id = progress.begin("Copying Saarthi to mybox", done: "Copied to mybox", total: 458_200_000, peer: "mybox")
        func item() -> TransferProgress.Item { progress.items.first { $0.id == id }! }
        clock += 2
        progress.update(id, bytes: 400_000)
        #expect(item().bytes == 400_000 && abs(item().rate - 200_000) < 1)
        clock += 2
        progress.update(id, bytes: 820_000)
        #expect(abs(item().rate - 203_000) < 1)
        #expect(TransferProgress.line(item()).hasPrefix("Copying Saarthi to mybox · 820 KB of 458 MB · 203 KB/s · "))
        clock += 29
        progress.checkStalls()
        #expect(!item().stalled)
        clock += 1
        progress.checkStalls()
        #expect(item().stalled)
        #expect(TransferProgress.line(item()) == "Copying Saarthi to mybox · 820 KB of 458 MB · waiting for mybox")
        progress.update(id, bytes: 820_000)
        #expect(item().stalled)
        clock += 2
        progress.update(id, bytes: 1_000_000)
        #expect(!item().stalled && !TransferProgress.line(item()).contains("waiting"))
        let local = progress.begin("Copying a", done: "Copied", total: 10)
        clock += 100
        progress.checkStalls()
        #expect(progress.items.first { $0.id == local }?.stalled == false)
        progress.finish(id)
        progress.finish(local)
    }

    @Test func itShowsLateSaysDoneThenFadesAndAFailureStays() async throws {
        let progress = TransferProgress()
        progress.showAfter = .milliseconds(80)
        progress.doneHold = .milliseconds(400)
        func until(_ check: () -> Bool) async throws {
            for _ in 0..<300 where !check() { try await Task.sleep(for: .milliseconds(10)) }
        }
        let box = FilePlace.box(alias: "mybox", path: "/srv/work")
        let quick = progress.begin("Copying a to mybox", done: "Copied to mybox", place: box.child("a"))
        progress.finish(quick)
        #expect(progress.items.isEmpty)
        var cancelled = false
        let slow = progress.begin("Copying b to mybox", done: "Copied to mybox", place: box, total: 100, cancel: { cancelled = true })
        #expect(progress.shown(under: box, window: nil).isEmpty)
        try await until { !progress.shown(under: box, window: nil).isEmpty }
        #expect(progress.shown(under: box, window: nil).map(\.id) == [slow])
        #expect(progress.shown(under: .mac("/srv/work"), window: nil).isEmpty)
        progress.update(slow, bytes: 40)
        #expect(progress.items.first?.fraction == 0.4)
        progress.cancel(slow)
        #expect(cancelled)
        progress.finish(slow)
        #expect(progress.items.first?.state == .done && progress.items.first?.bytes == 100)
        let finished = Date()
        try await until { progress.items.isEmpty }
        #expect(progress.items.isEmpty && Date().timeIntervalSince(finished) >= 0.39)
        var retried = 0
        let failing = progress.begin("Moving c to mybox", done: "Moved to mybox", window: "box:mybox:/srv/work", retry: { retried += 1 })
        progress.finish(failing, failure: "Nothing was moved.")
        try await Task.sleep(for: .milliseconds(500))
        #expect(progress.shown(under: nil, window: "box:mybox:/srv/work").first?.state == .failed("Nothing was moved."))
        progress.retry(failing)
        #expect(retried == 1 && progress.items.isEmpty)
        let gone = progress.begin("Copying d", done: "Copied")
        progress.finish(gone, failure: "Cancelled", cancelled: true)
        #expect(progress.items.isEmpty)
    }

    @Test func theBarIsTwoLinesAndNeverCutsANumber() {
        #expect(TransferProgress.size(601_100_000) == "601 MB" && TransferProgress.size(2_123_694_504) == "2.12 GB")
        #expect(TransferProgress.size(2_100_000_000) == "2.1 GB" && TransferProgress.size(2_000_000_000) == "2 GB")
        #expect(TransferProgress.size(42_500_000) == "42.5 MB" && TransferProgress.size(999_600) == "1 MB" && TransferProgress.size(500) == "500 bytes")
        #expect(TransferProgress.speed(3_140_000) == "3.1 MB/s" && TransferProgress.speed(42_400_000) == "42 MB/s")
        var item = TransferProgress.Item(
            id: UUID(), title: "Copying NCDEX to mybox", doneTitle: "Copied to mybox", place: nil, window: nil, sampled: Date(), peer: "mybox")
        item.total = 2_123_694_504
        item.bytes = 601_100_000
        item.rate = 4_200_000
        #expect(TransferProgress.head(item) == "Copying NCDEX to mybox")
        #expect(TransferProgress.details(item) == [
            "601 MB of 2.12 GB · 4.2 MB/s · 6 min left", "601 MB of 2.12 GB · 6 min left", "601 MB of 2.12 GB",
        ])
        item.state = .waiting
        #expect(TransferProgress.details(item) == ["601 MB of 2.12 GB · Paused · waiting for mybox"])
        item.state = .paused
        #expect(TransferProgress.details(item) == ["601 MB of 2.12 GB · Paused"])
        item.state = .running
        item.resuming = true
        #expect(TransferProgress.head(item) == "Resuming NCDEX to mybox…" && TransferProgress.details(item) == ["601 MB of 2.12 GB"])
        let why = "The copy of NCDEX on mybox didn't match: 114980 of 115013 files. Nothing was moved; Retry goes on from it."
        item.state = .failed(why)
        #expect(TransferProgress.head(item) == "Copying NCDEX to mybox" && TransferProgress.details(item) == [why])
        item.state = .done
        #expect(TransferProgress.head(item) == "Copied to mybox · 2.12 GB" && TransferProgress.details(item).isEmpty)
    }

    @Test func pauseResumeAndAResumableFailureReachTheirCarry() {
        let progress = TransferProgress()
        var said: [String] = []
        let id = progress.begin(
            "Copying NCDEX to mybox", done: "Copied to mybox", total: 100, peer: "mybox", shown: true, cancel: { said.append("cancel") },
            retry: { said.append("retry") }, pause: { said.append("pause") }, resume: { said.append("resume") })
        func item() -> TransferProgress.Item? { progress.items.first { $0.id == id } }
        #expect(item()?.pausable == true && item()?.shown == true)
        progress.pause(id)
        progress.paused(id)
        #expect(item()?.state == .paused && !item()!.running && item()!.live)
        progress.resume(id)
        progress.running(id)
        progress.waiting(id)
        #expect(item()?.state == .waiting)
        progress.running(id)
        progress.finish(id, failure: "It stopped.", resumable: true)
        #expect(item()?.resumable == true)
        progress.retry(id)
        progress.cancel(id)
        #expect(item() != nil && said == ["pause", "resume", "retry", "cancel"])
        progress.finish(id, failure: "Cancelled", cancelled: true)
        #expect(item() == nil)
    }

    @Test func cancelAsksKeepOrRemovePartialOnTheRow() {
        let progress = TransferProgress()
        var clock = Date(timeIntervalSince1970: 1_000)
        progress.now = { clock }
        var said: [String] = []
        let carry = progress.begin(
            "Copying NCDEX to mybox", done: "Copied to mybox", total: 100, peer: "mybox", shown: true, cancel: { said.append("cancel") },
            retry: { said.append("retry") }, pause: { said.append("pause") }, resume: { said.append("resume") })
        progress.waiting(carry)
        #expect(progress.canResume(carry))
        progress.resume(carry)
        #expect(said == ["resume"])
        progress.running(carry)
        progress.askCancel(carry)
        #expect(progress.asking == carry && said == ["resume"], "nothing stopped yet")
        progress.keepPartial(carry)
        #expect(progress.asking == nil && said == ["resume", "pause"])
        progress.paused(carry)
        progress.askCancel(carry)
        progress.keepPartial(carry)
        #expect(said == ["resume", "pause"])
        progress.askCancel(carry)
        clock = clock.addingTimeInterval(0.2)
        #expect(!progress.removePartial(carry) && progress.asking == carry && said == ["resume", "pause"])
        clock = clock.addingTimeInterval(progress.armAfter)
        #expect(progress.removePartial(carry) && progress.asking == nil && said == ["resume", "pause", "cancel"])
        #expect(!progress.removePartial(carry), "once")
        progress.finish(carry, failure: "It stopped.", resumable: true)
        progress.askCancel(carry)
        #expect(progress.asking == carry)
        progress.remove(carry)
        #expect(progress.asking == nil)
        var stopped = false
        let chat = progress.begin("Copying chat to mybox", done: "Copied", shown: true, cancel: { stopped = true })
        progress.askCancel(chat)
        #expect(stopped && progress.asking == nil && !progress.canResume(chat))
    }

    @Test func aRelaunchGoesOnFromTheCheckpoints() async throws {
        let root = "/tmp/ktp-\(UUID().uuidString.prefix(6))"
        defer { try? FileManager.default.removeItem(atPath: root) }
        try FileManager.default.createDirectory(atPath: root + "/from/proj", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: root + "/into", withIntermediateDirectories: true)
        try Data("hello\n".utf8).write(to: URL(fileURLWithPath: root + "/from/proj/a.txt"))
        try Data("notes\n".utf8).write(to: URL(fileURLWithPath: root + "/from/notes.md"))
        let journals = CarryJournals(directory: URL(fileURLWithPath: root + "/transfers"))
        let running = CarryJournal(items: [CarryItem(source: .mac(root + "/from/proj"))], into: .mac(root + "/into"), move: false)
        var paused = CarryJournal(items: [CarryItem(source: .mac(root + "/from/notes.md"))], into: .mac(root + "/into"), move: false)
        paused.state = .paused
        try Data("no".utf8).write(to: URL(fileURLWithPath: paused.landing(0).path))
        journals.save(running)
        journals.save(paused)
        let progress = TransferProgress()
        progress.doneHold = .milliseconds(10)
        let carries = FileCarries(journals: journals, transfers: progress)
        carries.restore()
        #expect(progress.items.first { $0.id == running.id }?.resuming == true)
        #expect(progress.items.first { $0.id == paused.id }?.state == .paused)
        #expect(await waitFor(60) { journals.load(running.id) == nil })
        #expect(FileManager.default.contentsEqual(atPath: root + "/from/proj", andPath: root + "/into/proj"))
        #expect(carries.active == 0 && journals.load(paused.id)?.state == .paused)
        carries.cancel(paused.id)
        #expect(await waitFor(60) { journals.load(paused.id) == nil })
        #expect(try FileManager.default.contentsOfDirectory(atPath: root + "/into") == ["proj"])
    }

    @Test func tryNowCallsOffTheWaitSoTheRetryNeverRunsTwice() async throws {
        let root = "/tmp/ktp-\(UUID().uuidString.prefix(6))"
        defer { try? FileManager.default.removeItem(atPath: root) }
        try FileManager.default.createDirectory(atPath: root + "/from", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: root + "/into", withIntermediateDirectories: true)
        try Data("notes\n".utf8).write(to: URL(fileURLWithPath: root + "/from/notes.md"))
        let journals = CarryJournals(directory: URL(fileURLWithPath: root + "/transfers"))
        let progress = TransferProgress()
        progress.doneHold = .milliseconds(10)
        let carries = FileCarries(journals: journals, transfers: progress)
        let clock = HeldWaits()
        carries.sleep = { await clock.sleep($0) }
        let ends = Counter()
        carries.start([CarryItem(source: .mac(root + "/from/notes.md"))], into: .mac(root + "/into"), move: false) { _ in ends.n += 1 }
        let id = try #require(progress.items.first?.id)
        let state = { progress.items.first { $0.id == id }?.state }
        carries.slept()
        #expect(await waitFor(30) { clock.count == 1 })
        #expect(carries.runs == 1 && state() == .waiting)
        carries.resume(id)
        #expect(carries.runs == 2 && state() == .running)
        carries.slept()
        #expect(await waitFor(30) { clock.count == 2 })
        #expect(state() == .waiting)
        clock.end(0)
        for _ in 0..<50 { await Task.yield() }
        #expect(carries.runs == 2 && state() == .waiting)
        clock.end(1)
        #expect(await waitFor(30) { journals.load(id) == nil })
        #expect(carries.runs == 3 && ends.n == 1 && carries.active == 0)
        #expect(FileManager.default.contentsEqual(atPath: root + "/from/notes.md", andPath: root + "/into/notes.md"))
    }

    @Test func aCarryStartedFromAWindowIsSaidThere() async throws {
        let root = "/tmp/ktp-\(UUID().uuidString.prefix(6))"
        defer { try? FileManager.default.removeItem(atPath: root) }
        try FileManager.default.createDirectory(atPath: root + "/from", withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: root + "/Downloads", withIntermediateDirectories: true)
        try Data("big\n".utf8).write(to: URL(fileURLWithPath: root + "/from/big.bin"))
        let journals = CarryJournals(directory: URL(fileURLWithPath: root + "/transfers"))
        let progress = TransferProgress()
        progress.doneHold = .seconds(60)
        let carries = FileCarries(journals: journals, transfers: progress)
        let window = "box:mybox"
        carries.start([CarryItem(source: .mac(root + "/from/big.bin"))], into: .mac(root + "/Downloads"), move: false, window: window) { _ in }
        let id = try #require(progress.items.first?.id)
        #expect(progress.shown(under: nil, window: window).map(\.id) == [id])
        #expect(await waitFor(30) { progress.items.first { $0.id == id }?.state == .done })
        #expect(progress.shown(under: nil, window: window).map(\.id) == [id])

        carries.start([CarryItem(source: .mac(root + "/from/gone.bin"))], into: .mac(root + "/Downloads"), move: false, window: window) { _ in }
        let failed = try #require(progress.items.last?.id)
        #expect(await waitFor(30) { if case .failed = progress.items.first(where: { $0.id == failed })?.state { true } else { false } })
        #expect(progress.shown(under: nil, window: window).contains { $0.id == failed })
    }
}

private final class HeldWaits: @unchecked Sendable {
    private let lock = NSLock()
    private var held: [CheckedContinuation<Void, Never>] = []
    var count: Int { lock.withLock { held.count } }
    func sleep(_: Duration) async { await withCheckedContinuation { c in lock.withLock { held.append(c) } } }
    func end(_ index: Int) { lock.withLock { held[index] }.resume() }
}

@MainActor private final class Counter { var n = 0 }

@MainActor
private func waitFor(_ seconds: Double, _ check: () -> Bool) async -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while !check() {
        if Date() > end { return false }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return true
}
