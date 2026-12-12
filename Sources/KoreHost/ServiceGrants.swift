import AgentTools
import Foundation
import KoreTrust
import LinkProtocol

extension ServiceGrantStore {
    package init(grants: URL) { self.init(folder: grants.appendingPathComponent("services", isDirectory: true)) }
}

package enum HostServiceCommands {
    package static func ask(_ request: ServiceRequest, paths: HostPaths) -> Result<String, ServiceGrantError.Said> {
        guard let data = HostToolServer.exchange(BoxTools.encode(BoxServiceAllow(request)), at: paths.agentSocket.path, wait: HostDaemon.serviceAskWait + 10)
        else { return .failure(.init("kore-host isn't running on this box: start it, then try again.")) }
        guard let result = try? JSONDecoder().decode(BoxToolResult.self, from: data) else { return .failure(.init("kore-host's answer couldn't be read.")) }
        return result.ok ? .success(result.text) : .failure(.init(result.text, code: 1))
    }

    package static func adminRefusal(_ what: String, paths: HostPaths, inChat: Bool, wait: Double = 10) -> String? {
        if inChat { return HostDaemon.adminInChatLine }
        guard HostLock.held(paths.lock) else { return nil }
        guard let data = HostToolServer.exchange(BoxTools.encode(BoxAdminAsk(what)), at: paths.agentSocket.path, wait: wait),
            let result = try? JSONDecoder().decode(BoxToolResult.self, from: data)
        else { return noAnswerLine }
        return result.ok ? nil : result.text
    }

    package static let noAnswerLine = "kore-host is running but didn't answer whether this shell is a Kore chat's, so no devices changed: try again."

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
