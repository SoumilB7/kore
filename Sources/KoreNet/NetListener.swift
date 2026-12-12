import Foundation
import Tailnet

package final class NetListener: Sendable {
    package static let port: UInt16 = 47470

    package static func configured(_ env: [String: String] = ProcessInfo.processInfo.environment) -> UInt16 {
        env["KORE_NET_PORT"].flatMap(UInt16.init).flatMap { $0 == 0 ? nil : $0 } ?? port
    }

    package static func helperArguments(_ port: UInt16) -> [String] { port == Self.port ? [] : ["-port", "\(port)"] }

    package static var macPort: UInt16 {
        #if DEBUG
        configured()
        #else
        port
        #endif
    }

    package let sockets: [TailnetListenSocket]
    private let limiter: PreAuthLimiter

    package init(addresses: [String], port: UInt16 = NetListener.port, allowed: Set<String>? = nil, limiter: PreAuthLimiter = PreAuthLimiter()) throws {
        try Self.check(addresses, allowed: allowed)
        var bound: [TailnetListenSocket] = []
        do {
            for address in addresses { bound.append(.tcp(try Sockets.listenTCP(address, port: port))) }
        } catch {
            for socket in bound { Sockets.closeFD(socket.fd) }
            throw error
        }
        sockets = bound
        self.limiter = limiter
    }

    package init(sockets: [TailnetListenSocket], limiter: PreAuthLimiter = PreAuthLimiter()) {
        self.sockets = sockets
        self.limiter = limiter
    }

    package static func check(_ addresses: [String], allowed: Set<String>?) throws {
        guard !addresses.isEmpty else { throw SocketError.wildcard("") }
        for address in addresses {
            guard let ip = IPAddress(address) else {
                if address.isEmpty || address == "*" { throw SocketError.wildcard(address) }
                throw SocketError.badAddress(address)
            }
            guard !ip.isUnspecified else { throw SocketError.wildcard(address) }
            if let allowed, !allowed.contains(ip.description) && !allowed.contains(address) { throw SocketError.badAddress(address) }
        }
    }

    package func accept(on socket: TailnetListenSocket) throws -> (fd: Int32, remote: String)? {
        let (fd, remote) = try socket.accept()
        guard let remote, limiter.admit(remote) else {
            Sockets.closeFD(fd)
            return nil
        }
        return (fd, remote)
    }

    package func close() {
        for socket in sockets { Sockets.closeFD(socket.fd) }
    }
}
