import AgentTools
import Foundation
import KoreTrust
import LinkProtocol

extension ServiceGrantStore {
    /// A box's services: `grants/services`, apart from the link's grants (`GrantStore` reads only
    /// the files beside it), so no hello ever takes one.
    package init(grants: URL) { self.init(folder: grants.appendingPathComponent("services", isDirectory: true)) }
}

/// `kore-host allow --service` and `grants`, from the box's console.
package enum HostServiceCommands {
    /// The request to the daemon, which asks the owner's card: its answer, or why not.
    package static func ask(_ request: ServiceRequest, paths: HostPaths) -> Result<String, ServiceGrantError.Said> {
        guard let data = HostToolServer.exchange(BoxTools.encode(BoxServiceAllow(request)), at: paths.agentSocket.path, wait: HostDaemon.serviceAskWait + 10)
        else { return .failure(.init("kore-host isn't running on this box: start it, then try again.")) }
        guard let result = try? JSONDecoder().decode(BoxToolResult.self, from: data) else { return .failure(.init("kore-host's answer couldn't be read.")) }
        return result.ok ? .success(result.text) : .failure(.init(result.text, code: 1))
    }

    /// Whether this process may change the box's devices (T5): never from a Kore chat (its
    /// variable, or the running box's word on its process); with no box running, nothing runs a
    /// chat. A running box that doesn't answer refuses (FC3-1). The refusal's words, or nil.
    package static func adminRefusal(_ what: String, paths: HostPaths, inChat: Bool, wait: Double = 10) -> String? {
        if inChat { return HostDaemon.adminInChatLine }
        guard HostLock.held(paths.lock) else { return nil }
        guard let data = HostToolServer.exchange(BoxTools.encode(BoxAdminAsk(what)), at: paths.agentSocket.path, wait: wait),
            let result = try? JSONDecoder().decode(BoxToolResult.self, from: data)
        else { return noAnswerLine }
        return result.ok ? nil : result.text
    }

    /// A running box that didn't say whether this shell is a chat's.
    package static let noAnswerLine = "kore-host is running but didn't answer whether this shell is a Kore chat's, so no devices changed: try again."

    /// `grants`' service lines, each saying the owner device that allowed it, or that it's ignored.
    package static func lines(paths: HostPaths) -> [String] {
        let book = DeviceBook(folder: paths.devices)
        let machine = BoxIdentity.load(paths)?.device
        return ServiceCommands.lines(ServiceGrantStore(grants: paths.grants)) { grant in
            guard let machine, let by = grant.approval?.by, let record = try? book.record(by) else { return nil }
            let key = { (id: UUID) in id == by ? ServiceApproval.key(of: record) : nil }
            return ServicePasses.unapproved(grant, machine: machine, key: key) == nil ? record.name : nil
        }
    }
}
