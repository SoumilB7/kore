// ssh exits 255 on its own failures; the remote shell returns 126/127 when the command is missing.
package enum AttachExit: Int32, Sendable, CaseIterable {
    case ended = 0
    case broken = 1
    case usage = 2
    case notRunning = 3
    case noGrant = 4
    case noRuntime = 5

    package static let sshFailed: Int32 = 255
    package static let cantRun: Int32 = 126
    package static let notFound: Int32 = 127
}
