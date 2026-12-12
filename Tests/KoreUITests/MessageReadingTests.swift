import Foundation
import Testing

@testable import KoreUI

@MainActor
struct MessageReadingTests {
    private typealias Mark = TranscriptStore.MessageMark

    private static func built(_ id: String) -> Mark { Mark(place: .built(section: "s-" + id)) }

    @Test func pastTheLastMessageAmongPeersTheLastIsRead() {
        let reading = MessageReading()
        reading.list([Self.built("a"), Self.built("b")], sections: ["s-a", "s-b", "s-peer-1", "s-peer-2"])
        reading.moved("a", 10)
        #expect(reading.index == 0)
        reading.moved("a", nil)
        reading.moved("peer-1", 12)
        reading.moved("peer-2", 400)
        #expect(reading.index == 1, "lit tick stuck on a message read before: \(String(describing: reading.index))")
    }

    @Test func earlierMarksArrivingKeepTheTickOnTheSameMessage() {
        let reading = MessageReading()
        reading.list([Self.built("a"), Self.built("b")])
        reading.moved("b", 10)
        #expect(reading.index == 1)
        reading.moved("b", nil)
        reading.list([Mark(place: .earlier(0)), Mark(place: .earlier(1)), Mark(place: .earlier(2)), Self.built("a"), Self.built("b")])
        #expect(reading.index == 4, "tick moved off b to \(String(describing: reading.index))")
    }

    @Test func belowTheTopTheTurnAboveIsRead() {
        let reading = MessageReading()
        reading.list([Self.built("a"), Self.built("b")], sections: ["s-a", "s-peer-1", "s-b"])
        reading.moved("b", 300)
        #expect(reading.index == 0)
        reading.moved("peer-1", 120)
        #expect(reading.index == 0)
        reading.moved("peer-1", 20)
        #expect(reading.index == 0)
        reading.moved("b", 30)
        #expect(reading.index == 1)
    }

    @Test func aJumpToTheFirstLightsTheFirstOverRowsLeftBehind() {
        let reading = MessageReading()
        reading.height = 563
        let ids = (0..<30).map { "m\($0)" }
        reading.list(ids.map(Self.built), sections: ids.map { "s-" + $0 })
        reading.moved("m24", -60)
        reading.moved("m25", 13)
        reading.moved("m26", 141)
        #expect(reading.index == 25)
        reading.moved("m0", 0)
        reading.moved("m1", 128)
        reading.moved("m2", 256)
        #expect(reading.index == 0, "lit \(String(describing: reading.index)) after the jump to the first")
    }

    @Test func aRebuildForgetsTheOldRowsAndTheLastTurnIsRead() {
        let reading = MessageReading()
        reading.height = 600
        reading.list([Self.built("a"), Self.built("b"), Self.built("c")])
        reading.moved("b", 31)
        #expect(reading.index == 1)
        reading.rowsGone()
        reading.moved("c", 371)
        reading.isFollowing = { true }
        reading.moved("c", nil)
        reading.isFollowing = { false }
        #expect(reading.index == 2, "lit tick behind the turn read: \(String(describing: reading.index))")
        reading.moved("b", -200)
        reading.moved("c", 400)
        #expect(reading.index == 1)
    }

    @Test func aMessageSentFromTheEndIsReadThoughItsRowNeverReports() {
        let reading = MessageReading()
        reading.height = 600
        reading.list([Self.built("a"), Self.built("b")])
        reading.moved("b", 31)
        reading.moved("b", nil)
        reading.isFollowing = { true }
        reading.list([Self.built("a"), Self.built("b"), Self.built("c")])
        reading.isFollowing = { false }
        reading.moved("a", nil)
        #expect(reading.index == 2, "lit tick behind the message sent: \(String(describing: reading.index))")
        reading.moved("c", 500)
        reading.moved("b", -200)
        #expect(reading.index == 1)
    }

    @Test func theRowBeforeASentMessageLeavingWhileFollowedLightsTheSentOne() {
        let reading = MessageReading()
        reading.height = 600
        reading.list([Self.built("a"), Self.built("b")])
        reading.isFollowing = { true }
        reading.list([Self.built("a"), Self.built("b"), Self.built("c")])
        reading.moved("b", 305)
        #expect(reading.index == 0)
        reading.moved("b", -100)
        reading.moved("b", nil)
        reading.isFollowing = { false }
        reading.moved("a", nil)
        #expect(reading.index == 2, "lit tick behind the message sent: \(String(describing: reading.index))")
    }
}
