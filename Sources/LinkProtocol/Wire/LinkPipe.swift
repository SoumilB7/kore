import Foundation

package enum LinkPipe {
    package static let cap = "pipe"
    package static let ticketSeconds: TimeInterval = 60
    package static let perDevice = 2
    static let argvMax = 64
    static let wordMax = 4096

    package static func check(_ kind: ControlKind, _ args: ControlArgs) -> LinkPolicy.Verdict {
        switch kind {
        case .pipeOpen:
            return plainArgv(args.argv) ? .allow : .deny(.invalid, "Name the remote command.")
        case .pipeExpect:
            guard plainTicket(args.ticket), plainDevice(args.device) else { return .deny(.invalid, "Name the ticket and the box.") }
            return LinkFiles.plainPath(args.path) ? .allow : .deny(.invalid, "An absolute path.")
        case .pipeSend:
            guard plainTicket(args.ticket), plainDevice(args.device) else { return .deny(.invalid, "Name the ticket and the box.") }
            guard LinkFiles.plainPath(args.from), LinkFiles.plainPath(args.to) else { return .deny(.invalid, "Two absolute paths.") }
            return .allow
        default:
            return .deny(.invalid, LinkPolicy.notTaken)
        }
    }

    static func plainArgv(_ argv: [String]?) -> Bool {
        guard let argv, !argv.isEmpty, argv.count <= argvMax else { return false }
        return argv.allSatisfy { !$0.isEmpty && $0.utf8.count <= wordMax && !$0.contains("\0") }
    }

    static func plainTicket(_ ticket: String?) -> Bool { ticket.flatMap { Data(base64Encoded: $0) }?.count == 16 }

    static func plainDevice(_ device: String?) -> Bool { device.flatMap(UUID.init(uuidString:)) != nil }
}
