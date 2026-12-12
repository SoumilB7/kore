import AppKit
import KoreStorylines
import SwiftUI
import Testing

@testable import KoreUI

@Suite("hit targets", .serialized)
@MainActor
struct HitTargetTests {
    private final class Hits {
        var count = 0
    }

    private func clicks(dx: CGFloat, dy: CGFloat = 0, _ control: (Hits) -> some View) async throws -> Int {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: CGRect(x: -10000, y: -10000, width: 300, height: 200), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        // AppKit's window ordering animation stops the main run loop from its own thread and can end a test runner.
        window.animationBehavior = .none
        window.orderFront(nil)
        defer { window.orderOut(nil) }
        let hits = Hits()
        let host = NSHostingView(rootView: control(hits).frame(width: 300, height: 200))
        host.frame = CGRect(x: 0, y: 0, width: 300, height: 200)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        let point = host.convert(CGPoint(x: 150 + dx, y: 100 + dy), to: nil)
        await InputDriver(window: { window }, real: nil).click(at: point, in: window)
        return hits.count
    }

    private static let glyph = Size.closeGlyph
    private static let reach = HitTarget.reach(width: glyph, height: glyph)

    private func square(_ hits: Hits, reaching: Bool) -> some View {
        Button { hits.count += 1 } label: {
            Color.gray.frame(width: Self.glyph, height: Self.glyph).hitTarget(reaching ? Self.reach : EdgeInsets())
        }
        .buttonStyle(.plain)
        .hitTargetRoom(reaching ? Self.reach : EdgeInsets())
    }

    @Test func aSmallControlTakesClicksJustPastItsEdge() async throws {
        let edge = Self.glyph / 2
        #expect(try await clicks(dx: edge - 2) { square($0, reaching: false) } == 1)
        #expect(try await clicks(dx: edge + 2) { square($0, reaching: false) } == 0)
        #expect(try await clicks(dx: edge + 2) { square($0, reaching: true) } == 1)
        #expect(try await clicks(dx: -edge - 2) { square($0, reaching: true) } == 1)
    }

    @Test func noFurtherThanTheTarget() async throws {
        #expect(try await clicks(dx: Size.hitTarget / 2 + 1.5) { square($0, reaching: true) } == 0)
    }

    @Test func itSitsWhereItDid() {
        let hits = Hits()
        #expect(NSHostingView(rootView: square(hits, reaching: true).fixedSize()).fittingSize == CGSize(width: Self.glyph, height: Self.glyph))
        let small = NSHostingView(rootView: Button("Use reset") {}.smallButton().fixedSize()).fittingSize
        #expect(small.height == Size.smallButton)
    }

    @Test func aMiniIconButtonAndASmallButtonReach() async throws {
        let mini = Size.MessageActions.button / 2
        #expect(try await clicks(dx: mini + 0.5) { hits in IconButton(symbol: "doc.on.doc", kind: .mini, help: "Copy") { hits.count += 1 } } == 1)
        #expect(try await clicks(dx: mini + 2) { hits in IconButton(symbol: "doc.on.doc", kind: .mini, help: "Copy") { hits.count += 1 } } == 0)
        let small = Size.smallButton / 2
        #expect(try await clicks(dx: 0, dy: small + 1.5) { hits in Button("Use reset") { hits.count += 1 }.smallButton() } == 1)
        #expect(try await clicks(dx: 0, dy: -small - 1.5) { hits in Button("Use reset") { hits.count += 1 }.smallButton() } == 1)
    }
}
