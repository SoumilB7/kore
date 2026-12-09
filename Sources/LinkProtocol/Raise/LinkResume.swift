import Foundation
import KoreTrust

package enum LinkResume {
    package static func aid(_ cursors: [String: JSONValue]?) -> Int? { int(cursors?["attn"], "aid") }

    package static func rev(_ cursors: [String: JSONValue]?) -> Int? { int(cursors?["snapshot"], "rev") }

    private static func int(_ value: JSONValue?, _ key: String) -> Int? {
        guard case .object(let fields)? = value else { return nil }
        switch fields[key] {
        case .int(let n)?: return n >= 0 ? Int(n) : nil
        case .double(let d)? where d >= 0 && d == d.rounded() && d < 1e15: return Int(d)
        default: return nil
        }
    }

    package static func cursors(aid: Int?, rev: Int?) -> [String: JSONValue] {
        var out: [String: JSONValue] = [:]
        if let aid { out["attn"] = .object(["aid": .int(Int64(aid))]) }
        if let rev { out["snapshot"] = .object(["rev": .int(Int64(rev))]) }
        return out
    }
}
