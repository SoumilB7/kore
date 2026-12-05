import AppKit
import Foundation
import KoreLink
import KoreUI
import src

/// Each Arsenal tier in its own blue (the owner, 2026-12-04, `z-docs/design/arsenal-tier-blues.html`):
/// the chat's CLI logo on its tab and the top row's bolt both take the tier's colour, deeper as the
/// tier reaches further: Read, Window, Workspace, Device. One picture of the window per tier.
final class ArsenalTierBlues: ChatStoryline {
    override class var tags: Set<Tag> { [.agentChannel] }
    override class var script: CLIScript { CLIScript(turns: [CLIScript.reply("Ready.")]) }

    /// The tiers in order, with the colour each is drawn in (sRGB, 0…255).
    static let tiers: [(tier: ArsenalTier, rgb: (Int, Int, Int))] = [
        (.watch, (0xA3, 0xC3, 0xDC)), (.own, (0x6A, 0xB1, 0xE7)), (.drive, (0x3C, 0x97, 0xDD)), (.device, (0x4F, 0x6B, 0xED)),
    ]

    /// `element`'s pixels drawn in `rgb` (near it, past antialiasing): at least `least` of them.
    struct Tinted: Step {
        let what: String
        let element: @MainActor @Sendable (StoryContext) -> StoryID?
        let rgb: (Int, Int, Int)
        var label: String { "\(what) in #\(String(format: "%02X%02X%02X", rgb.0, rgb.1, rgb.2))" }
        var timeout: Duration? { .seconds(10) }

        @MainActor func run(_ story: StoryContext) async throws {
            try await story.idle()
            var found = 0
            do {
                try await story.until(label, timeout: .seconds(5)) {
                    guard let id = element(story), let rect = StoryElement(id)?.frame, let n = Self.near(rgb, in: rect, story) else { return false }
                    found = n
                    return n >= 6
                }
            } catch StoryFailure.timedOut {
                throw StoryFailure.expectation("\(found) pixels of that blue on \(what)")
            }
        }

        @MainActor static func near(_ rgb: (Int, Int, Int), in rect: CGRect, _ story: StoryContext) -> Int? {
            guard let frame = story.window?.contentView?.superview else { return nil }
            let crop = frame.convert(rect, from: nil).intersection(frame.bounds)
            guard !crop.isEmpty, let picture = frame.bitmapImageRepForCachingDisplay(in: crop) else { return nil }
            frame.cacheDisplay(in: crop, to: picture)
            // The colour as the picture holds it (its own space: a saturated blue drifts converted back).
            let want = NSColor(srgbRed: Double(rgb.0) / 255, green: Double(rgb.1) / 255, blue: Double(rgb.2) / 255, alpha: 1)
            guard let target = want.usingColorSpace(picture.colorSpace) else { return nil }
            let (r, g, b) = (target.redComponent, target.greenComponent, target.blueComponent)
            var n = 0
            for py in 0..<picture.pixelsHigh {
                for px in 0..<picture.pixelsWide {
                    guard let c = picture.colorAt(x: px, y: py) else { continue }
                    if abs(c.redComponent - r) < 0.05, abs(c.greenComponent - g) < 0.05, abs(c.blueComponent - b) < 0.05 { n += 1 }
                }
            }
            return n
        }
    }

    override func steps() -> [any Step] {
        let directory = URL(fileURLWithPath: "/tmp/katb-\(UUID().uuidString.prefix(8))", isDirectory: true)
        let logo: @MainActor @Sendable (StoryContext) -> StoryID? = { story in story.app.workspace?.tabs.first.map { StoryID.Tabs.tab($0.id).part(.arsenal) } }
        var steps: [any Step] = super.steps() + [
            Do("a socket of this run's, the switch on") { _ in
                AgentChannel.directory = directory
                AgentGrants.stopAll()
                Arsenal.shared.setAllowed(true)
            },
        ]
        if variant == .codex { steps.append(Do("Codex's Full access") { story in try story.activeChat().storySetMode("fullAccess") }) }
        steps += [Send("hello"), TurnFinished(1)]
        for (tier, rgb) in Self.tiers {
            steps += [
                Do("Arsenal at \(tier.title)") { story in Arsenal.shared.choose(tier, try story.activeChat()) },
                Expect("at \(tier.title)") { story in try story.activeChat().arsenal == tier },
                Tinted(what: "the tab's logo", element: logo, rgb: rgb),
                Tinted(what: "the top row's bolt", element: { _ in StoryID.Titlebar.arsenal }, rgb: rgb),
                Snapshot("arsenal-tier-\(tier.title.lowercased())"),
            ]
        }
        return steps + [Do("the switch off") { _ in Arsenal.shared.setAllowed(false) }]
    }
}
