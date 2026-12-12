import SwiftUI

enum Motion {
    static let fade = Animation.easeOut(duration: 0.15)
    static let fadeSlow = Animation.easeOut(duration: 0.25)
    static let glide = Animation.easeOut(duration: 0.25)
    static let drawIn = Animation.easeOut(duration: 0.18)
    static let progress = Animation.easeOut(duration: 0.3)
    static let promptBlink: TimeInterval = 1.1
}
