import Foundation

package enum NetNodeWire {
    package static let type = "net.node"

    package struct Node: Codable, Equatable, Sendable {
        package var t = NetNodeWire.type
        package var device: UUID
        package var identityKey: Data
        package var name: String
        package var on: Bool
        package var nodeKey: String?
        package var enrolled: UUID?
        package var os: String?
        package var tailnet: String?
        package var own: Own?
        package var nodeKeys: [String]?

        package init(
            device: UUID, identityKey: Data, name: String, on: Bool, nodeKey: String? = nil, enrolled: UUID? = nil, os: String? = nil, tailnet: String? = nil,
            own: Own? = nil, nodeKeys: [String]? = nil
        ) {
            self.own = own
            self.nodeKeys = nodeKeys
            self.os = os
            self.tailnet = tailnet
            self.device = device
            self.identityKey = identityKey
            self.name = name
            self.on = on
            self.nodeKey = nodeKey
            self.enrolled = enrolled
        }
    }

    package struct Own: Codable, Equatable, Sendable {
        package enum State: String, Codable, Sendable {
            case signedIn = "in"
            case signedOut = "out"
        }

        package enum Why: String, Codable, Sendable {
            case never
            case expired
            case loggedOut = "logged-out"
            case unreadable
        }

        package var state: State
        package var login: String?
        package var why: Why?
        package var page: String?

        package init(state: State, login: String? = nil, why: Why? = nil, page: String? = nil) {
            self.state = state
            self.login = login
            self.why = why
            self.page = page
        }

        package static func signedIn(_ login: String?) -> Own { Own(state: .signedIn, login: login) }
        package static func signedOut(_ why: Why, page: String? = nil) -> Own { Own(state: .signedOut, why: why, page: page) }

        package var signedIn: Bool { state == .signedIn }

        package var line: String {
            switch state {
            case .signedIn: return "Kore's tailnet: signed in" + (login.map { " as \($0)" } ?? "")
            case .signedOut:
                switch why {
                case .never?: return "Kore's tailnet: not signed in"
                case .expired?: return "Kore's tailnet: signed out · key expired"
                case .unreadable?: return "Kore's tailnet: signed out · its saved sign-in couldn't be opened"
                case .loggedOut?, nil: return "Kore's tailnet: signed out"
                }
            }
        }

        package var report: [String] {
            var lines = ["own: " + state.rawValue]
            if let login { lines.append("login: " + login) }
            if let why { lines.append("why: " + why.rawValue) }
            if let page { lines.append("page: " + page) }
            return lines
        }

        package static func parse(report output: String) -> Own? {
            var fields: [String: String] = [:]
            for line in output.split(whereSeparator: \.isNewline) {
                guard let colon = line.firstIndex(of: ":") else { continue }
                fields[line[..<colon].trimmingCharacters(in: .whitespaces)] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            }
            guard let state = fields["own"].flatMap(State.init(rawValue:)) else { return nil }
            return Own(
                state: state, login: fields["login"].flatMap { $0.isEmpty ? nil : $0 }, why: fields["why"].flatMap(Why.init(rawValue:)),
                page: fields["page"].flatMap { $0.hasPrefix("https://") ? $0 : nil })
        }

        package static func heard(running: Bool, needsLogin: Bool, login: String?, page: String?, keyExpiry: Date?, before: Own?, now: Date) -> Own? {
            if running {
                if let keyExpiry, keyExpiry <= now { return .signedOut(.expired, page: page) }
                if page == nil {
                    guard let login, !login.isEmpty else { return nil }
                    return .signedIn(login)
                }
            }
            guard needsLogin || page != nil else { return nil }
            let why: Why
            switch before {
            case let was? where was.signedIn: why = .loggedOut
            case let was?: why = was.why ?? .never
            case nil: why = .never
            }
            return .signedOut(why, page: page)
        }
    }

    package static func decode(_ data: Data) -> Node? { try? JSONDecoder().decode(Node.self, from: data) }
}
