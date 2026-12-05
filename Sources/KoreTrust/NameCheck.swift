import Foundation

/// A name a device gives itself, read as a person reads it on an Allow card (0.3.12, LS1-4): a
/// name with characters that change how it reads without showing (bidi overrides, zero-width
/// ones), letters of two scripts mixed (a Cyrillic "а" in "Pixel"), or one that reads like
/// another device's name here without being it ("Pixe1 9" beside "Pixel 9") is refused, never
/// shown on a card. The same name exactly is a reinstall, and the card's key print tells them apart.
package enum NameCheck {
    /// Why a device naming itself `name` is refused beside `others` (the names held now); nil
    /// when it's fine.
    package static func refusal(_ name: String, others: [String]) -> String? {
        if name.unicodeScalars.contains(where: hidden) { return "its name has hidden characters" }
        if mixedScripts(name) { return "its name mixes alphabets" }
        let mine = skeleton(name)
        if let like = others.first(where: { $0 != name && !mine.isEmpty && skeleton($0) == mine }) { return "its name looks like \(like)" }
        return nil
    }

    /// Format characters (bidi controls, zero-width joiners and spaces) and controls.
    static func hidden(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .format, .control, .privateUse, .unassigned: true
        default: false
        }
    }

    private enum Script { case latin, cyrillic, greek }

    private static func script(_ scalar: Unicode.Scalar) -> Script? {
        guard scalar.properties.isAlphabetic else { return nil }
        switch scalar.value {
        case 0x41...0x5A, 0x61...0x7A, 0xC0...0x24F, 0x1E00...0x1EFF: return .latin
        case 0x370...0x3FF, 0x1F00...0x1FFF: return .greek
        case 0x400...0x52F: return .cyrillic
        default: return nil
        }
    }

    /// Letters from more than one of Latin, Cyrillic and Greek.
    static func mixedScripts(_ name: String) -> Bool {
        Set(name.unicodeScalars.compactMap(script)).count > 1
    }

    /// How the name reads: case and accents folded, lookalike letters and digits made one
    /// (`0`/`о`/`ο` → o, `1`/`l`/`I`/`і` → l, `rn` → m …), spaces and punctuation dropped.
    static func skeleton(_ name: String) -> String {
        let folded = name.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: Locale(identifier: "en_US_POSIX"))
        var out = ""
        for scalar in folded.unicodeScalars {
            if let mapped = confusable[scalar] { out += mapped; continue }
            guard scalar.properties.isAlphabetic || scalar.properties.numericType != nil else { continue }
            out.unicodeScalars.append(scalar)
        }
        return out.replacingOccurrences(of: "rn", with: "m").replacingOccurrences(of: "vv", with: "w")
    }

    private static let confusable: [Unicode.Scalar: String] = {
        var map: [Unicode.Scalar: String] = [:]
        let groups: [(String, String)] = [
            ("o", "0оοօ"), ("l", "1iіıɩӏ|!"), ("a", "аα@"), ("e", "еε3"), ("c", "сϲ"), ("p", "рρ"), ("x", "хχ"), ("y", "уγ"), ("k", "кκ"),
            ("b", "вβ8"), ("h", "һ"), ("n", "пη"), ("m", "м"), ("t", "тτ7"), ("s", "ѕ5$"), ("j", "ј"), ("g", "9ɡ"), ("z", "2"), ("u", "υ"), ("v", "ν"),
            ("w", "ѡω"), ("d", "ԁ"), ("q", "ԛ"),
        ]
        for (to, from) in groups { for scalar in from.unicodeScalars { map[scalar] = to } }
        return map
    }()
}
