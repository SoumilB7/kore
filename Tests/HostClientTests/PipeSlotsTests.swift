import Foundation
import HostClient
import LinkProtocol
import Synchronization
import Testing

/// This Mac's copies over a box's pipes: two at once (the box's own cap), the rest in turn, each
/// told how many are ahead, each starting by itself as a slot frees (2026-12-05: six chats pasted
/// at once, three failed with the box's refusal).
@MainActor
@Suite("pipe slots")
struct PipeSlotsTests {
    @Test func twoGoAtOnceTheRestWaitInTurnAndStartAsSlotsFree() async {
        let slots = PipeSlots(perBox: 2)
        let first = await slots.take("mybox")
        let second = await slots.take("mybox")
        #expect(first && second)
        var places: [Int: [Int]] = [:]
        var started: [Int] = []
        var waiters: [Task<Bool, Never>] = []
        for n in 3...6 {
            waiters.append(Task { @MainActor in
                let got = await slots.take("mybox") { places[n, default: []].append($0) }
                if got { started.append(n) }
                return got
            })
            await settle()
        }
        // Four waiting: 2, 3, 4 and 5 ahead of each.
        #expect(slots.running("mybox") == 2 && slots.waiting("mybox") == 4)
        #expect(places[3]?.last == 2 && places[4]?.last == 3 && places[5]?.last == 4 && places[6]?.last == 5)
        // Another box isn't held up.
        #expect(await slots.take("otherbox"))
        // One ends: the first waiting starts, the others move up.
        slots.give("mybox")
        #expect(await waiters[0].value)
        await settle()
        #expect(started == [3] && places[4]?.last == 2 && places[6]?.last == 4)
        // One waiting is cancelled: it leaves the line, the ones behind move up.
        waiters[1].cancel()
        #expect(await waiters[1].value == false)
        await settle()
        #expect(slots.waiting("mybox") == 2 && places[5]?.last == 2 && places[6]?.last == 3)
        // The rest start as slots free, in order; all of them in the end.
        for _ in 0..<4 { slots.give("mybox"); await settle() }
        #expect(started == [3, 5, 6] && slots.running("mybox") == 0 && slots.waiting("mybox") == 0)
    }

    @Test func withinGivesItsSlotBackHoweverItEnds() async {
        let slots = PipeSlots(perBox: 1)
        let ran = await slots.within("mybox") { 7 }
        #expect(ran == 7 && slots.running("mybox") == 0)
        #expect(PipeSlots.waitingLine(1) == "Waiting · 1 copy ahead" && PipeSlots.waitingLine(2) == "Waiting · 2 copies ahead")
    }

    /// Over a pipe, rsync's "unexpected end of file" is the pipe's end: never "over SSH".
    @Test func aPipesEndIsNeverSaidAsSSH() {
        let said = "rsync: unexpected end of file"
        #expect(BoxCopyWords.why(status: 255, said: said, overPipe: false) == .unreachable)
        #expect(BoxCopyWords.why(status: 255, said: said, overPipe: true) == .pipeBroke)
        #expect(BoxCopyWords.line(.pipeBroke, box: "mybox") == "mybox can't be reached right now")
        #expect(BoxCopyWords.why(status: 255, said: "kore pipe: Two copies to this box are running already", overPipe: true) == .busy)
    }

    /// A box-to-box send waits on the sender's two pipes into the receiver, apart from this Mac's
    /// two there and from the reverse direction's.
    @Test func boxToBoxSendsWaitOnTheirOwnPair() async {
        let slots = PipeSlots(perBox: 2)
        let mac1 = await slots.take("b"), mac2 = await slots.take("b")
        let ab = await slots.take(PipeSlots.between("a", "b"))
        let ba = await slots.take(PipeSlots.between("b", "a"))
        #expect(mac1 && mac2 && ab && ba)
        #expect(PipeSlots.between("a", "b") == "b from a" && PipeSlots.between("a", "b") != PipeSlots.between("b", "a"))
        #expect(slots.running("b") == 2 && slots.running("b from a") == 1 && slots.running("a from b") == 1)
        #expect(PipeSlots.waitingLine(1) == "Waiting · 1 copy ahead" && PipeSlots.waitingLine(3) == "Waiting · 3 copies ahead")
    }

    func settle() async { for _ in 0..<10 { await Task.yield() } }
}
