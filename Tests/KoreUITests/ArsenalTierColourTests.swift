import AppKit
import SwiftUI
import Testing

@testable import KoreUI
@testable import src

/// Each Arsenal tier's own blue (the owner, 2026-12-04, `z-docs/design/arsenal-tier-blues.html`),
/// read by every place that shows a chat's Arsenal: its CLI logo (tab, History, boards), its
/// working spinner and its prompt mark, the top row's bolt and the tiers popup
/// (`Theme.Arsenal.color`). Off, each keeps its own colours.
@MainActor
@Suite("Arsenal tier colours")
struct ArsenalTierColourTests {
    static let blues: [ArsenalTier: UInt32] = [.watch: 0xA3C3DC, .own: 0x6AB1E7, .drive: 0x3C97DD, .device: 0x4F6BED]

    /// A colour's sRGB as 0xRRGGBB.
    static func hex(_ color: Color) -> UInt32 {
        let c = NSColor(color).usingColorSpace(.sRGB)!
        let byte = { (v: CGFloat) in UInt32((v * 255).rounded()) }
        return byte(c.redComponent) << 16 | byte(c.greenComponent) << 8 | byte(c.blueComponent)
    }

    @Test func everyTintedPlaceReadsItsTiersColour() {
        for (tier, blue) in Self.blues {
            #expect(Self.hex(Theme.Arsenal.color(tier)) == blue, "\(tier)")
            #expect(ProviderLogo.tint(tier).map(Self.hex) == blue, "logo \(tier)")
            for provider in [ProviderDescriptor.claude, .codex] {
                #expect(Self.hex(WorkingSpinner.tint(provider, arsenal: tier)) == blue, "spinner \(provider.id) \(tier)")
                #expect(Self.hex(BackgroundPrompt(provider: provider, arsenal: tier).tint) == blue, "prompt \(provider.id) \(tier)")
            }
        }
        // Four blues, one each; Device's is the palette's royal.
        #expect(Set(Self.blues.keys.map { Self.hex(Theme.Arsenal.color($0)) }).count == 4)
        #expect(Self.hex(Theme.Blue.royal) == 0x4F6BED)
    }

    @Test func offKeepsEachItsOwnColours() {
        #expect(ProviderLogo.tint(nil) == nil)
        #expect(Self.hex(WorkingSpinner.tint(.claude)) == Self.hex(WorkingSpinner.claude))
        #expect(Self.hex(WorkingSpinner.tint(.codex)) == Self.hex(.white))
    }

    @Test func theTiersAreReadWindowWorkspaceDevice() {
        #expect(ArsenalTier.allCases.filter(\.built).map(\.title) == ["Read", "Window", "Workspace", "Device"])
        #expect(ArsenalTier.allCases.filter(\.built).map(\.rawValue) == ["watch", "own", "drive", "device"])
    }
}
