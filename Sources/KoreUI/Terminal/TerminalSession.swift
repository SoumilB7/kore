import Foundation
import SwiftTerm

@MainActor
protocol TerminalSession: AnyObject {
    var id: UUID { get }
    var title: String { get }
    var ended: Bool { get }
    var failure: String? { get }
    var terminalView: TerminalView { get }
    var hasWork: Bool { get }
    func start()
    func close(immediately: Bool)
    func leave()
}

extension TerminalSession {
    func leave() { close(immediately: true) }
}
