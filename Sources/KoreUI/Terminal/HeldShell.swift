import AppKit
import Foundation
import SwiftTerm

@MainActor
final class HeldShell: TerminalSession {
    let id = UUID()
    let title = "Terminal"
    let ended = true
    let failure: String?
    let terminalView = TerminalView(frame: .zero)
    let hasWork = false

    init(_ line: String) { failure = line }

    func start() {}
    func close(immediately: Bool) {}
}
