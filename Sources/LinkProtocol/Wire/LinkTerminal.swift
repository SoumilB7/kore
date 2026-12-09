import Foundation

package struct PtyOpen: Codable, Sendable, Equatable {
    package static let type = "pty.open"
    package var t = PtyOpen.type
    package var id: String
    package var cwd: String
    package var cols: Int
    package var rows: Int
    package var shell: String?

    package init(id: String, cwd: String, cols: Int, rows: Int, shell: String? = nil) {
        self.id = id
        self.cwd = cwd
        self.cols = cols
        self.rows = rows
        self.shell = shell
    }
}

package struct PtyAttach: Codable, Sendable, Equatable {
    package static let type = "pty.attach"
    package var t = PtyAttach.type
    package var id: String
    package var ptyId: String
    package var after: Int64?
    package var cols: Int?
    package var rows: Int?

    package init(id: String, ptyId: String, after: Int64?, cols: Int? = nil, rows: Int? = nil) {
        self.id = id
        self.ptyId = ptyId
        self.after = after
        self.cols = cols
        self.rows = rows
    }
}

package struct PtyInput: Codable, Sendable, Equatable {
    package static let type = "pty.input"
    package var t = PtyInput.type
    package var ptyId: String
    package var data: String

    package init(ptyId: String, data: Data) {
        self.ptyId = ptyId
        self.data = data.base64EncodedString()
    }

    package var bytes: Data? { Data(base64Encoded: data) }
}

package struct PtyResize: Codable, Sendable, Equatable {
    package static let type = "pty.resize"
    package var t = PtyResize.type
    package var ptyId: String
    package var cols: Int
    package var rows: Int

    package init(ptyId: String, cols: Int, rows: Int) {
        self.ptyId = ptyId
        self.cols = cols
        self.rows = rows
    }
}

package struct PtyClose: Codable, Sendable, Equatable {
    package static let type = "pty.close"
    package var t = PtyClose.type
    package var ptyId: String

    package init(ptyId: String) { self.ptyId = ptyId }
}

package struct PtyList: Codable, Sendable, Equatable {
    package static let type = "pty.list"
    package var t = PtyList.type
    package var id: String

    package init(id: String) { self.id = id }
}

package struct PtyListed: Codable, Sendable, Equatable {
    package struct Entry: Codable, Sendable, Equatable {
        package var ptyId: String
        package var cwd: String
        package var shell: String
        package var left: Int64

        package init(ptyId: String, cwd: String, shell: String, left: Int64) {
            (self.ptyId, self.cwd, self.shell, self.left) = (ptyId, cwd, shell, left)
        }
    }

    package var t = "result"
    package var id: String
    package var ok = true
    package var ptys: [Entry]

    package init(id: String, ptys: [Entry]) {
        self.id = id
        self.ptys = ptys
    }
}

package struct PtyResult: Codable, Sendable, Equatable {
    package var t = "result"
    package var id: String
    package var ok: Bool
    package var code: ResultCode?
    package var message: String?
    package var ptyId: String?
    package var shell: String?
    package var exited: Int32?
    package var gone: Bool?

    package init(
        id: String, ok: Bool, code: ResultCode? = nil, message: String? = nil, ptyId: String? = nil, shell: String? = nil, exited: Int32? = nil,
        gone: Bool? = nil
    ) {
        self.id = id
        self.ok = ok
        self.code = code
        self.message = message
        self.ptyId = ptyId
        self.shell = shell
        self.exited = exited
        self.gone = gone
    }

    package static func refused(_ id: String, _ code: ResultCode, _ message: String, gone: Bool? = nil) -> PtyResult {
        PtyResult(id: id, ok: false, code: code, message: message, gone: gone)
    }
}

package struct PtyOutput: Codable, Sendable, Equatable {
    package static let type = "pty.output"
    package var t = PtyOutput.type
    package var ptyId: String
    package var seq: Int64
    package var data: String
    package var reset: Bool?

    package init(ptyId: String, seq: Int64, data: Data, reset: Bool = false) {
        self.ptyId = ptyId
        self.seq = seq
        self.data = data.base64EncodedString()
        self.reset = reset ? true : nil
    }

    package var bytes: Data? { Data(base64Encoded: data) }
}

package struct PtyExit: Codable, Sendable, Equatable {
    package static let type = "pty.exit"
    package var t = PtyExit.type
    package var ptyId: String
    package var code: Int32

    package init(ptyId: String, code: Int32) {
        self.ptyId = ptyId
        self.code = code
    }
}

package struct PtyState: Codable, Sendable, Equatable {
    package static let type = "pty.state"
    package var t = PtyState.type
    package var ptyId: String
    package var busy: Bool

    package init(ptyId: String, busy: Bool) {
        self.ptyId = ptyId
        self.busy = busy
    }
}

package enum PtyWire {
    package static let maxPerGrant = 8
    package static let scrollback = 256 * 1024
    package static let coalesce: TimeInterval = 1.0 / 60
    package static let chunkMax = 96 * 1024
    package static let inputMax = 64 * 1024
    package static let detachedLife: TimeInterval = 24 * 60 * 60
    package static let listCap = "ptyList"
    static let sizeMax = 4000

    package static func validSize(_ cols: Int, _ rows: Int) -> Bool { (1...sizeMax).contains(cols) && (1...sizeMax).contains(rows) }
}
