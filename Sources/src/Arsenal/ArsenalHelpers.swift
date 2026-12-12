import Foundation

package enum ArsenalHelpers {
    package static func isHelper(_ opener: ArsenalOpener?) -> Bool { opener != nil }

    package static func isHelper(_ opener: ArsenalOpener?, of key: String) -> Bool {
        guard let by = opener?.by else { return false }
        return ArsenalKeys.same(by, key)
    }

    package static func opened(_ opener: ArsenalOpener?, by key: String, in turns: Set<String>) -> Bool {
        guard isHelper(opener, of: key), let turn = opener?.turn else { return false }
        return turns.contains(turn)
    }
}

extension Chat {
    package var isHelper: Bool { ArsenalHelpers.isHelper(opener) }

    package func isHelper(of key: String) -> Bool { ArsenalHelpers.isHelper(opener, of: key) }

    package func takeOver() { opener = nil }
}
