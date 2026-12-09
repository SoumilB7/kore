import Darwin
import Foundation
import KoreCore
import LinkProtocol

// LOCAL_PEERTOKEN names the process that last used the socket (pid + version), so re-read it at every ask.
enum AgentCaller {
    package struct Peer: Sendable, Equatable {
        package let pid: pid_t
        package let token: Data
        package let ancestors: [pid_t]
    }

    package enum Verdict: Equatable, Sendable {
        case chat(pass: String)
        case external
        case mismatch
    }

    static let depthMax = 64

    package static func identity(_ fd: Int32) -> (pid: pid_t, token: Data)? {
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0, uid == getuid(), let token = LinkIdentity.peerToken(fd) else { return nil }
        let pid = token.withUnsafeBytes { $0.load(fromByteOffset: 5 * MemoryLayout<UInt32>.size, as: UInt32.self) }
        return (pid_t(pid), token)
    }

    package static func peer(_ fd: Int32, pid: pid_t, token: Data) -> Peer? {
        guard let tree = chain(of: pid, parent: parent(of:)), LinkIdentity.peerToken(fd) == token else { return nil }
        return Peer(pid: pid, token: token, ancestors: tree)
    }

    // proc_bsdshortinfo is readable for root-owned processes (login, sshd); the full BSD info record is not.
    package static func parent(of pid: pid_t) -> pid_t? {
        var info = proc_bsdshortinfo()
        let size = Int32(MemoryLayout<proc_bsdshortinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &info, size) == size, info.pbsi_status != SZOMB else { return nil }
        return pid_t(info.pbsi_ppid)
    }

    package static func chain(of pid: pid_t, parent: (pid_t) -> pid_t?) -> [pid_t]? {
        var gone = false
        let tree = ancestors(of: pid) { current in
            let up = parent(current)
            if up == nil { gone = true }
            return up
        }
        return gone ? nil : tree
    }

    package static func ancestors(of pid: pid_t, parent: (pid_t) -> pid_t?) -> [pid_t] {
        var out: [pid_t] = []
        var next: pid_t? = pid
        while let current = next, current > 1, out.count < depthMax, !out.contains(current) {
            out.append(current)
            next = parent(current)
        }
        return out
    }

    package static func verdict(ancestors: [pid_t], pass: String?, clis: [String: pid_t]) -> Verdict {
        let byPid = Dictionary(clis.map { ($0.value, $0.key) }, uniquingKeysWith: { a, _ in a })
        if let tree = ancestors.lazy.compactMap({ byPid[$0] }).first {
            return pass == tree ? .chat(pass: tree) : .mismatch
        }
        return pass == nil || pass?.isEmpty == true ? .external : .mismatch
    }
}
