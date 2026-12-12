import AppKit
import KoreUI

package struct Press: Step {
    let target: Locator
    package var label: String { "Press \(target)" }
    package init(_ target: Locator) { self.target = target }

    package func run(_ story: StoryContext) async throws {
        try await story.input.press(try await story.element(target))
    }
}

struct Click: Step {
    let target: Locator
    let count: Int
    let modifiers: NSEvent.ModifierFlags
    package var label: String {
        (count == 2 ? "Double-click " : "Click ") + (modifiers.isEmpty ? "" : KeyChord.symbols(modifiers) + " ") + target.description
    }
    package init(_ target: Locator, count: Int = 1, modifiers: NSEvent.ModifierFlags = []) {
        self.target = target
        self.count = count
        self.modifiers = modifiers
    }

    package func run(_ story: StoryContext) async throws {
        try await story.input.click(try await story.element(target), count: count, modifiers: modifiers)
    }
}

struct RightClick: Step {
    let target: Locator
    package var label: String { "Right-click \(target)" }
    package init(_ target: Locator) { self.target = target }

    package func run(_ story: StoryContext) async throws {
        try await story.input.rightClick(try await story.element(target))
    }
}

package struct Hover: Step {
    let target: Locator
    package var label: String { "Hover \(target)" }
    package init(_ target: Locator) { self.target = target }

    package func run(_ story: StoryContext) async throws {
        try await story.input.hover(try await story.element(target))
    }
}

struct RealClick: Step {
    let target: Locator
    package var label: String { "Really click \(target)" }
    package init(_ target: Locator) { self.target = target }

    package func run(_ story: StoryContext) async throws {
        try await story.input.realClick(try await story.element(target))
    }
}

struct RealKey: Step {
    let chord: KeyChord
    package var label: String { "Really press \(chord)" }
    package init(_ chord: KeyChord) { self.chord = chord }

    package func run(_ story: StoryContext) async throws { try await story.input.realKey(chord) }
}

package struct Key: Step {
    let chord: KeyChord
    package var label: String { "Key \(chord)" }
    package init(_ chord: KeyChord) { self.chord = chord }

    package func run(_ story: StoryContext) async throws { try await story.input.key(chord) }
}

struct KeyIn: Step {
    let title: String
    let chord: KeyChord
    package var label: String { "Key \(chord) in “\(title)”" }
    package init(_ title: String, _ chord: KeyChord) {
        self.title = title
        self.chord = chord
    }

    package func run(_ story: StoryContext) async throws {
        let window = try await story.wait("the “\(title)” window") { [title] in
            NSApp.windows.first { $0.title == title && $0.isVisible }
        }
        try await story.input.key(chord, in: window)
    }
}

struct TypeText: Step {
    let text: String
    package var label: String { "Type “\(text.count > 40 ? text.prefix(40) + "…" : Substring(text))”" }
    package init(_ text: String) { self.text = text }

    package func run(_ story: StoryContext) async throws { try await story.input.type(text) }
}

package struct Scroll: Step {
    let target: Locator
    let to: ScrollTarget
    package var label: String { "Scroll \(target) to \(to)" }
    package init(_ target: Locator, to: ScrollTarget) {
        self.target = target
        self.to = to
    }

    package func run(_ story: StoryContext) async throws {
        try await story.input.scroll(try await story.element(target), to: to)
    }
}

struct Wheel: Step {
    let target: Locator
    let points: CGFloat
    package var label: String { "Turn the wheel over \(target) by \(Int(points)) pt" }
    package init(_ target: Locator, by points: CGFloat) {
        self.target = target
        self.points = points
    }

    package func run(_ story: StoryContext) async throws {
        try await story.input.wheel(try await story.element(target), by: points)
    }
}

struct ScrollSideways: Step {
    let target: Locator
    let dx: CGFloat
    let dy: CGFloat
    package var label: String { "Scroll \(target) by (\(Int(dx)), \(Int(dy)))" }
    package init(_ target: Locator, dx: CGFloat, dy: CGFloat = 0) {
        self.target = target
        self.dx = dx
        self.dy = dy
    }

    package func run(_ story: StoryContext) async throws {
        try await story.input.scrollSideways(try await story.element(target), dx: dx, dy: dy)
    }
}

struct PasteText: Step {
    let text: String
    package var label: String { "Paste \(text.count) characters" }
    package init(_ text: String) { self.text = text }

    package func run(_ story: StoryContext) async throws { try await story.input.paste(text) }
}

package struct Drag: Step {
    let target: Locator
    let onto: Locator?
    let by: @MainActor (StoryContext) throws -> CGVector
    package var label: String { onto.map { "Drag \(target) onto \($0)" } ?? "Drag \(target)" }
    package init(_ target: Locator, to onto: Locator) {
        self.target = target
        self.onto = onto
        self.by = { _ in .zero }
    }
    package init(_ target: Locator, by: @escaping @MainActor (StoryContext) throws -> CGVector) {
        self.target = target
        self.onto = nil
        self.by = by
    }
    package init(_ target: Locator, by: CGVector) { self.init(target, by: { _ in by }) }

    package func run(_ story: StoryContext) async throws {
        let from = try await story.element(target)
        guard let onto else { return try await story.input.pointerDrag(from, by: try by(story)) }
        try await story.input.drag(from, to: try await story.element(onto))
    }
}

struct DoubleClick: Step {
    let target: Locator
    package var label: String { "Double-click \(target)" }
    package init(_ target: Locator) { self.target = target }

    package func run(_ story: StoryContext) async throws {
        try await story.input.pointerClick(try await story.element(target), count: 2)
    }
}

struct ExpectHittable: Step {
    let target: Locator
    package var label: String { "Expect \(target) hittable" }
    package init(_ target: Locator) { self.target = target }

    package func run(_ story: StoryContext) async throws {
        let element = try await story.element(target)
        if let cover = story.input.cover(element) { throw StoryFailure.expectation("\(target) is covered by \(cover)") }
    }
}

struct WaitForElement: Step {
    let target: Locator
    package var label: String { "Wait for \(target)" }
    package let timeout: Duration?
    package init(_ target: Locator, timeout: Duration? = nil) {
        self.target = target
        self.timeout = timeout
    }

    package func run(_ story: StoryContext) async throws { _ = try await story.element(target, timeout: timeout) }
}

struct ExpectElement: Step {
    package enum State: Sendable, CustomStringConvertible {
        case exists, absent, visible
        package var description: String {
            switch self {
            case .exists: "exists"
            case .absent: "is gone"
            case .visible: "is in view"
            }
        }
    }

    let target: Locator
    let state: State
    package var label: String { "Expect \(target) \(state)" }
    package let timeout: Duration?
    package init(_ target: Locator, _ state: State = .exists, timeout: Duration? = nil) {
        self.target = target
        self.state = state
        self.timeout = timeout
    }

    package func run(_ story: StoryContext) async throws {
        switch state {
        case .exists: _ = try await story.element(target, timeout: timeout)
        case .absent:
            do {
                try await story.until("\(target) \(state)", timeout: timeout) {
                    if case .found = target.resolve(story.app) { false } else { true }
                }
            } catch StoryFailure.timedOut {
                throw StoryFailure.expectation("\(target) \(state)")
            }
        case .visible:
            let element = try await story.element(target, timeout: timeout)
            do {
                try await story.until("\(target) \(state)", timeout: timeout) {
                    guard let frame = element.frame, let content = element.window?.contentView?.frame else { return false }
                    return content.intersects(frame)
                }
            } catch StoryFailure.timedOut {
                throw StoryFailure.expectation("\(target) \(state)")
            }
        }
    }
}
