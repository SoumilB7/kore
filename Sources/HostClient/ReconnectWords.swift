import Foundation

package enum ReconnectWords {
    package static func status(name: String, trying: HostRoute?, node: String?, via: String?, tried: [String], gaveUp: Bool, sshNoRoute: Bool = false) -> String {
        let list = triedList(sshNoRoute ? tried.filter { $0 != "ssh" } : tried)
        let why = sshNoRoute ? " · SSH needs Tailscale on this Mac" : ""
        if gaveUp { return "Can't reach \(name)" + (list.map { " · tried " + $0 } ?? "") + why }
        if sshNoRoute, trying != .net { return "Reconnecting…" + (list.map { " · tried " + $0 } ?? "") + why }
        switch trying {
        case .net?:
            guard let node else { return "Reconnecting over the tailnet" }
            return "Reconnecting over " + (node.lowercased().contains("-kore") ? "Kore's tailnet" : "Tailscale") + " · " + node
        case .ssh?:
            return "Reconnecting over SSH" + (via.map { " · via " + $0 } ?? "")
        case nil:
            return "Reconnecting…" + (list.map { " · tried " + $0 } ?? "")
        }
    }

    static func triedList(_ tried: [String]) -> String? {
        let words = tried.map { $0 == "net" ? "the tailnet" : "SSH" }
        switch words.count {
        case 0: return nil
        case 1: return words[0]
        default: return words.dropLast().joined(separator: ", ") + " and " + words.last!
        }
    }
}

extension HostConnection {
    package var reconnectLine: String {
        let net = KoreNetSwitch.shared
        return ReconnectWords.status(
            name: NodeNames.name(alias), trying: trying, node: net?.dialling[alias], via: net?.sshVia[alias] ?? nil, tried: tried, gaveUp: gaveUp,
            sshNoRoute: net?.sshNoRoute.contains(alias) == true)
    }
}
