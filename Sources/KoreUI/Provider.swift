import AppKit
import SwiftUI
import src

typealias Provider = ProviderDescriptor

struct ProviderLogo: View {
    let provider: Provider
    var size: CGFloat = 16
    var arsenal: ArsenalTier? = nil

    static func tint(_ arsenal: ArsenalTier?) -> Color? { arsenal.map(Theme.Arsenal.color) }

    var body: some View {
        let tint = Self.tint(arsenal)
        Image(nsImage: provider.logo)
            .renderingMode(tint == nil ? nil : .template)
            .resizable()
            .aspectRatio(contentMode: .fit)
            .frame(width: size, height: size)
            .foregroundStyle(tint ?? Theme.text)
    }
}

struct ChatLogo: View {
    let chat: Chat
    var size: CGFloat = 16
    var story: StoryID? = nil

    var body: some View {
        let tier = chat.arsenal
        let logo = ProviderLogo(provider: chat.provider, size: size, arsenal: tier)
            .overlay { if ProviderLogo.tint(tier) != nil, let story { Color.clear.storyMark(story.part(.arsenal)) } }
        if chat.services.onBox, Arsenal.shared.deviceEnded.contains(chat.id) {
            logo
                .overlay(alignment: .bottomTrailing) {
                    Circle().fill(Theme.Arsenal.color(.device)).frame(width: Size.dot, height: Size.dot).offset(x: Size.chipBadge.width, y: -Size.chipBadge.height)
                }
                .tip(Arsenal.deviceEndedLine)
        } else {
            logo
        }
    }
}

extension ModeOption {
    var tint: Color? { rung?.color }
}

struct ModeIcon: View {
    let mode: ModeOption
    var glyph: CGFloat?

    var body: some View {
        let size = (glyph.map { $0 * mode.iconSize / 16 } ?? mode.iconSize) * Zoom.shared.scale
        Image(nsImage: ModeIcons.image(mode.icon))
            .resizable()
            .aspectRatio(contentMode: .fit)
            .frame(width: size, height: size)
    }
}

extension ModeIcons {
    @MainActor private static var cache: [String: NSImage] = [:]

    @MainActor static func image(_ svg: String) -> NSImage {
        if let image = cache[svg] { return image }
        let image = NSImage(data: Data(svg.utf8)) ?? NSImage()
        image.size = NSSize(width: 16, height: 16)
        image.isTemplate = true
        cache[svg] = image
        return image
    }
}

extension ProviderDescriptor {
    @MainActor var logo: NSImage {
        if let image = Self.logos[id] { return image }
        let image = NSImage(data: Data(logoSVG.utf8)) ?? NSImage()
        image.size = NSSize(width: 24, height: 24)
        image.isTemplate = logoIsTemplate
        Self.logos[id] = image
        return image
    }

    @MainActor private static var logos: [String: NSImage] = [:]
}
