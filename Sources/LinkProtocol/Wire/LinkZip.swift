import CZlib
import Foundation

/// Frame compression on the link (0.3.14, the replica doc's §7b "Network"): a frame's payload
/// over `threshold` goes deflated (raw DEFLATE, RFC 1951), marked by one leading byte JSON never
/// starts with. Negotiated: a host's welcome lists `cap`, a client that sees it may send deflated
/// frames and says it takes them back (`capsType`), and only then does the host send them. A peer
/// from before never sees one.
///
/// Every peer from 0.3.14 reads both kinds. A frame is deflated only when it comes out smaller;
/// inflating stops at the reader's frame limit, so a small frame can't stand for a huge one.
package enum LinkZip {
    /// In a welcome's caps: this host reads deflated frames and sends them to a client that says
    /// it reads them too.
    package static let cap = "deflate"
    /// A client's word that it reads deflated frames (`{"t":"link.caps","caps":["deflate"]}`), sent
    /// once, after a welcome that listed `cap`.
    package static let capsType = "link.caps"
    /// The first byte of a deflated payload (ASCII unit separator: never JSON's first byte).
    package static let marker: UInt8 = 0x1F
    /// Payloads at most this long go as they are: a frame this small gains little.
    package static let threshold = 2048

    package struct Unreadable: Error, CustomStringConvertible {
        package let description: String
    }

    /// The client's word, as it goes.
    package static let capsMessage = Data(#"{"caps":["deflate"],"t":"link.caps"}"#.utf8)

    /// Whether a frame (its payload, unpacked) is a client's `capsType` that lists `cap`.
    package static func saysCaps(_ payload: Data) -> Bool {
        guard payload.count < 512, let object = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else { return false }
        return object["t"] as? String == capsType && (object["caps"] as? [String])?.contains(cap) == true
    }

    /// `payload` as it goes: deflated and marked when it's over `threshold` and comes out smaller.
    package static func pack(_ payload: Data) -> Data {
        guard payload.count > threshold, let packed = deflate(payload), packed.count + 1 < payload.count else { return payload }
        var out = Data(capacity: packed.count + 1)
        out.append(marker)
        out.append(packed)
        return out
    }

    package static func isPacked(_ frame: Data) -> Bool { frame.first == marker }

    /// A frame as it was sent: a deflated one inflated (at most `max` bytes), any other as it is.
    package static func unpack(_ frame: Data, max: Int) throws -> Data {
        guard frame.first == marker else { return frame }
        return try inflate(frame.dropFirst(), max: max)
    }

    // MARK: zlib, raw DEFLATE

    static func deflate(_ input: Data) -> Data? {
        var stream = z_stream()
        guard deflateInit2_(&stream, Z_DEFAULT_COMPRESSION, Z_DEFLATED, -MAX_WBITS, 8, Z_DEFAULT_STRATEGY, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK
        else { return nil }
        defer { deflateEnd(&stream) }
        let bound = Int(deflateBound(&stream, uLong(input.count)))
        var output = Data(count: bound)
        let status: Int32 = input.withUnsafeBytes { (inBytes: UnsafeRawBufferPointer) in
            output.withUnsafeMutableBytes { (outBytes: UnsafeMutableRawBufferPointer) in
                stream.next_in = UnsafeMutablePointer(mutating: inBytes.bindMemory(to: Bytef.self).baseAddress)
                stream.avail_in = uInt(input.count)
                stream.next_out = outBytes.bindMemory(to: Bytef.self).baseAddress
                stream.avail_out = uInt(bound)
                return CZlib.deflate(&stream, Z_FINISH)
            }
        }
        guard status == Z_STREAM_END else { return nil }
        output.count = Int(stream.total_out)
        return output
    }

    static func inflate(_ input: Data, max: Int) throws -> Data {
        var stream = z_stream()
        guard inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK else {
            throw Unreadable(description: "zlib wouldn't start")
        }
        defer { inflateEnd(&stream) }
        var output = Data()
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        let input = Data(input)
        var status = Z_OK
        try input.withUnsafeBytes { (inBytes: UnsafeRawBufferPointer) in
            stream.next_in = UnsafeMutablePointer(mutating: inBytes.bindMemory(to: Bytef.self).baseAddress)
            stream.avail_in = uInt(input.count)
            repeat {
                let wrote: Int = chunk.withUnsafeMutableBytes { (out: UnsafeMutableRawBufferPointer) in
                    stream.next_out = out.bindMemory(to: Bytef.self).baseAddress
                    stream.avail_out = uInt(out.count)
                    status = CZlib.inflate(&stream, Z_NO_FLUSH)
                    return out.count - Int(stream.avail_out)
                }
                guard status == Z_OK || status == Z_STREAM_END else { throw Unreadable(description: "a deflated frame Kore couldn't read") }
                output.append(contentsOf: chunk[0..<wrote])
                guard output.count <= max else { throw Unreadable(description: "a deflated frame over the limit") }
                if status == Z_OK, wrote == 0, stream.avail_in == 0 { throw Unreadable(description: "a deflated frame cut short") }
            } while status != Z_STREAM_END
        }
        return output
    }
}

/// Bytes on the link by frame type, each way: as the frame was (`raw`) and as it went (`wire`,
/// after `LinkZip`), counted at the frame layer by both ends (G13).
package final class LinkBytes: @unchecked Sendable {
    package struct Count: Equatable, Sendable {
        package var frames = 0
        package var raw = 0
        package var wire = 0
    }

    private let lock = NSLock()
    private var sentBy: [String: Count] = [:]
    private var receivedBy: [String: Count] = [:]

    package init() {}

    package func sent(_ raw: Data, wire: Int) { add(&sentBy, Self.type(raw), raw: raw.count, wire: wire) }
    package func received(_ raw: Data, wire: Int) { add(&receivedBy, Self.type(raw), raw: raw.count, wire: wire) }

    private func add(_ table: inout [String: Count], _ type: String, raw: Int, wire: Int) {
        lock.withLock {
            table[type, default: Count()].frames += 1
            table[type, default: Count()].raw += raw
            table[type, default: Count()].wire += wire
        }
    }

    package var sent: [String: Count] { lock.withLock { sentBy } }
    package var received: [String: Count] { lock.withLock { receivedBy } }

    /// All frames one way.
    package static func total(_ table: [String: Count]) -> Count {
        table.values.reduce(into: Count()) {
            $0.frames += $1.frames
            $0.raw += $1.raw
            $0.wire += $1.wire
        }
    }

    package func reset() {
        lock.withLock {
            sentBy = [:]
            receivedBy = [:]
        }
    }

    /// A frame's top-level `t`, found by one pass over its bytes (no parse, nothing kept): "?" when
    /// it has none. Keys may come in any order, and nested objects' `t`s don't count.
    package static func type(_ raw: Data) -> String {
        raw.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) -> String in
            let quote = UInt8(ascii: "\""), slash = UInt8(ascii: "\\")
            var depth = 0
            var index = 0
            var key = true
            while index < bytes.count {
                let byte = bytes[index]
                if byte == quote {
                    // A string: a key at the top whose name is `t` has the type next.
                    let start = index + 1
                    index = start
                    while index < bytes.count, bytes[index] != quote { index += bytes[index] == slash ? 2 : 1 }
                    if depth == 1, key, index == start + 1, bytes[start] == UInt8(ascii: "t") {
                        var at = index + 1
                        while at < bytes.count, bytes[at] == UInt8(ascii: " ") || bytes[at] == UInt8(ascii: ":") { at += 1 }
                        guard at < bytes.count, bytes[at] == quote else { return "?" }
                        var end = at + 1
                        while end < bytes.count, bytes[end] != quote { end += bytes[end] == slash ? 2 : 1 }
                        guard end <= bytes.count, end - at - 1 < 64 else { return "?" }
                        return String(decoding: UnsafeRawBufferPointer(rebasing: bytes[(at + 1)..<min(end, bytes.count)]), as: UTF8.self)
                    }
                } else if byte == UInt8(ascii: "{") || byte == UInt8(ascii: "[") {
                    depth += 1
                    key = byte == UInt8(ascii: "{")
                } else if byte == UInt8(ascii: "}") || byte == UInt8(ascii: "]") {
                    depth -= 1
                } else if byte == UInt8(ascii: ",") {
                    key = true
                } else if byte == UInt8(ascii: ":") {
                    key = false
                }
                index += 1
            }
            return "?"
        }
    }
}

/// One side's sending lane with compression (a Mac's link to a box): frames are handed on in
/// order. A large one is deflated on the lane's own queue, never on the caller's thread, then
/// handed on back on `deliver` (the caller's: main); a small one goes at once unless one before
/// it is still being deflated. An urgent frame (a Stop, a lower: INV-16) goes at once always, so
/// it never waits behind a large frame being deflated.
package final class LinkZipLane: @unchecked Sendable {
    private let queue = DispatchQueue(label: "kore.link.zip", qos: .userInitiated)
    private let deliver: DispatchQueue
    private let lock = NSLock()
    private var packing = false
    /// Frames in the queue or waiting on `deliver`: a small frame waits behind them.
    private var inFlight = 0
    package let bytes: LinkBytes
    /// How a large frame is packed (a test holds it to show an urgent one going first).
    package var pack: @Sendable (Data) -> Data = LinkZip.pack

    package init(bytes: LinkBytes = LinkBytes(), deliver: DispatchQueue = .main) {
        self.bytes = bytes
        self.deliver = deliver
    }

    /// Deflates what goes from now (the peer said it reads it).
    package var on: Bool {
        get { lock.withLock { packing } }
        set { lock.withLock { packing = newValue } }
    }

    /// Sends `payload` through `write` (on `deliver`, the caller's queue).
    package func send(_ payload: Data, urgent: Bool = false, _ write: @escaping @Sendable (Data) -> Void) {
        let queued: Bool = lock.withLock {
            guard packing, !urgent, payload.count > LinkZip.threshold || inFlight > 0 else { return false }
            inFlight += 1
            return true
        }
        guard queued else {
            bytes.sent(payload, wire: payload.count)
            return write(payload)
        }
        let pack = pack
        queue.async { [self] in
            let out = payload.count > LinkZip.threshold ? pack(payload) : payload
            bytes.sent(payload, wire: out.count)
            lock.withLock { ready.append((out, write)) }
            deliver.async { [self] in handOn() }
        }
    }

    /// Packed frames waiting for `deliver`, in order.
    private var ready: [(Data, @Sendable (Data) -> Void)] = []

    /// Writes what's packed, in order (on `deliver`).
    private func handOn() {
        let due: [(Data, @Sendable (Data) -> Void)] = lock.withLock {
            defer { ready = [] }
            return ready
        }
        for (out, write) in due {
            write(out)
            lock.withLock { inFlight -= 1 }
        }
    }

    /// Frames still being deflated or handed on.
    package var waiting: Int { lock.withLock { inFlight } }

    /// Deflates what the queue holds and writes it all now (on `deliver`: Kore quitting, before
    /// its last word).
    package func flush() {
        queue.sync {}
        handOn()
    }
}
