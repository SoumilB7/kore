import Foundation

package enum JobWire {
    package static let cap = "jobs"
    package static let ask = "host.job"
    package static let result = "host.job.result"

    package enum Job: String, Codable, Sendable {
        case detect
        case agent
        case tool
        case git
        case upgrade
    }

    package struct Ask: Codable, Equatable, Sendable {
        package var t = JobWire.ask
        package var id: String
        package var job: Job
        package var deep: Bool?
        package var name: String?
        package var email: String?
        package var relogin: Bool?

        package init(id: String, job: Job, deep: Bool? = nil, name: String? = nil, email: String? = nil, relogin: Bool? = nil) {
            self.id = id
            self.job = job
            self.deep = deep
            self.name = name
            self.email = email
            self.relogin = relogin
        }
    }

    package struct Result: Codable, Equatable, Sendable {
        package var t = JobWire.result
        package var id: String
        package var status: Int32
        package var output: String
        package var refused: Bool?

        package init(id: String, status: Int32, output: String, refused: Bool? = nil) {
            self.id = id
            self.status = status
            self.output = output
            self.refused = refused
        }

        package var ok: Bool { status == 0 && refused != true }
        package var lastLine: String {
            output.split(whereSeparator: \.isNewline).last.map { String($0).trimmingCharacters(in: .whitespaces) } ?? ""
        }
    }

    package static let outputMax = 64 * 1024

    package static func limit(_ job: Job) -> Duration {
        switch job {
        case .detect, .git: .seconds(30)
        case .upgrade: .seconds(120)
        case .agent, .tool: .seconds(900)
        }
    }

    package static func check(_ ask: Ask) -> String? {
        func plain(_ text: String?, max: Int) -> Bool {
            guard let text else { return true }
            return !text.isEmpty && text.count <= max && !text.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
        }
        switch ask.job {
        case .detect, .upgrade:
            return nil
        case .agent:
            return ask.name.flatMap(BoxAgent.init(rawValue:)) == nil ? "Not a CLI Kore installs." : nil
        case .tool:
            return ask.name.map(BoxMachine.installable.contains) == true ? nil : "Not a tool Kore installs."
        case .git:
            guard ask.name != nil || ask.email != nil else { return "A name or an email." }
            return plain(ask.name, max: 200) && plain(ask.email, max: 200) ? nil : "A name and an email of one line each."
        }
    }
}
