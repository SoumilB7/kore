import Foundation

package enum UpdateWire {
    package static let cap = "update"
    package static let pushCap = "updatePush"
    package static let push = "host.update.push"
    package static let keep = "host.keep"
    package static let update = "host.update"
    package static let result = "host.update.result"
    package static let get = "host.update.get"
    package static let piece = "host.update.piece"
    package static let fromMac = "mac"
    package static let pieceSize = 128 * 1024

    package struct Keep: Codable, Equatable, Sendable {
        package var t = UpdateWire.keep
        package var on: Bool
        package var by: String

        package init(on: Bool, by: String) {
            self.on = on
            self.by = by
        }
    }

    package struct Update: Codable, Equatable, Sendable {
        package var t = UpdateWire.update
        package var id: String
        package var version: String
        package var by: String
        package var from: String?

        package init(id: String, version: String, by: String, from: String? = nil) {
            self.id = id
            self.version = version
            self.by = by
            self.from = from
        }
    }

    package struct Push: Codable, Equatable, Sendable {
        package var t = UpdateWire.push
        package var id: String
        package var version: String
        package var commit: String?
        package var by: String
        package var downgrade: Bool?

        package init(id: String, version: String, commit: String?, by: String, downgrade: Bool? = nil) {
            self.id = id
            self.version = version
            self.commit = commit
            self.by = by
            self.downgrade = downgrade
        }
    }

    package struct Get: Codable, Equatable, Sendable {
        package var t = UpdateWire.get
        package var id: String
        package var name: String
        package var offset: Int

        package init(id: String, name: String, offset: Int) {
            self.id = id
            self.name = name
            self.offset = offset
        }
    }

    package struct Piece: Codable, Equatable, Sendable {
        package var t = UpdateWire.piece
        package var id: String
        package var name: String
        package var offset: Int
        package var total: Int
        package var data: String
        package var sha256: String?

        package init(id: String, name: String, offset: Int, total: Int, data: String, sha256: String? = nil) {
            self.id = id
            self.name = name
            self.offset = offset
            self.total = total
            self.data = data
            self.sha256 = sha256
        }
    }

    package struct Result: Codable, Equatable, Sendable {
        package enum Outcome: String, LenientEnum { case started, busy, current, failed, offline, older, unknown }
        package var t = UpdateWire.result
        package var id: String
        package var outcome: Outcome
        package var line: String
        package var asset: String?

        package init(id: String, outcome: Outcome, line: String, asset: String? = nil) {
            self.id = id
            self.outcome = outcome
            self.line = line
            self.asset = asset
        }
    }
}
