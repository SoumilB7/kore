import Foundation

package struct ModelFamily: Equatable {
    package let name: String
    package let members: [Member]

    package struct Member: Equatable {
        package let model: ModelOption
        package let version: String?
    }

    package var newest: ModelOption { members[0].model }

    package var versionless: Bool { members.count == 1 && members[0].version == nil }

    package static func group(_ models: [ModelOption]) -> [ModelFamily] {
        var order: [String] = []
        var members: [String: [Member]] = [:]
        for model in models {
            let (family, version) = split(model.name)
            let key = version == nil ? "\u{0}" + model.id : family
            if members[key] == nil { order.append(key) }
            members[key, default: []].append(Member(model: model, version: version))
        }
        return order.map { key in
            let list = members[key] ?? []
            let sorted = list.enumerated().sorted { a, b in
                let (x, y) = (a.element.version ?? "", b.element.version ?? "")
                if x != y, newer(x, y) || newer(y, x) { return newer(x, y) }
                return a.offset < b.offset
            }.map(\.element)
            let name = key.hasPrefix("\u{0}") ? (list.first?.model.name ?? "") : key
            return ModelFamily(name: name, members: sorted)
        }
    }

    package static func split(_ name: String) -> (family: String, version: String?) {
        var pieces: [(separator: Substring, word: Substring)] = []
        var index = name.startIndex
        while index < name.endIndex {
            let wordStart = name[index...].firstIndex { !isSeparator($0) } ?? name.endIndex
            let wordEnd = name[wordStart...].firstIndex(where: isSeparator) ?? name.endIndex
            pieces.append((name[index..<wordStart], name[wordStart..<wordEnd]))
            index = wordEnd
        }
        guard let at = pieces.firstIndex(where: { isVersion($0.word) }) else { return (name, nil) }
        let version = String(pieces[at].word)
        pieces.remove(at: at)
        if at == 0, !pieces.isEmpty { pieces[0].separator = "" }
        let family = pieces.map { String($0.separator) + $0.word }.joined().trimmingCharacters(in: .whitespaces)
        return family.isEmpty ? (name, nil) : (family, version)
    }

    package static func newer(_ a: String, _ b: String) -> Bool {
        let (x, y) = (numbers(a), numbers(b))
        for i in 0..<max(x.count, y.count) {
            let (p, q) = (i < x.count ? x[i] : 0, i < y.count ? y[i] : 0)
            if p != q { return p > q }
        }
        return false
    }

    private static func numbers(_ version: String) -> [Int] {
        version.split(separator: ".").map { Int($0) ?? 0 }
    }

    private static func isSeparator(_ c: Character) -> Bool { c == " " || c == "-" || c == "_" }

    private static func isVersion(_ word: Substring) -> Bool {
        let parts = word.split(separator: ".", omittingEmptySubsequences: false)
        return !parts.isEmpty && parts.allSatisfy { !$0.isEmpty && $0.count <= 6 && $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }
    }

    package static func fold(_ widths: [CGFloat], more: CGFloat, gap: CGFloat, room: CGFloat) -> Int {
        let all = widths.reduce(0, +) + gap * CGFloat(max(widths.count - 1, 0))
        if all <= room + 0.5 { return widths.count }
        var used = more
        var shown = 0
        for width in widths {
            guard used + width + gap <= room + 0.5 else { break }
            used += width + gap
            shown += 1
        }
        return shown
    }
}

@MainActor
package enum CarriedControls {
    package static func fitted(
        model: String?, effort: String?, among models: [ModelOption], place: String
    ) -> (model: String?, effort: String?, notes: [String]) {
        guard !models.isEmpty else { return (model, effort, []) }
        var notes: [String] = []
        let scale = EffortScale.levels(models)
        var option: ModelOption?
        if let model {
            option = ArsenalModels.match(model, in: models)
            if option == nil { notes.append("\(model) isn't \(place) · on the default model") }
        }
        guard let effort else { return (option?.id, nil, notes) }
        let offered = option.map(\.efforts) ?? scale
        guard !offered.isEmpty, !offered.contains(effort), let near = EffortScale.fallback(effort, offered: offered, scale: scale) else {
            return (option?.id, offered.isEmpty ? nil : effort, notes)
        }
        notes.append("\(EffortScale.name(effort)) isn't \(option.map { "on " + $0.name } ?? place) · \(EffortScale.name(near))")
        return (option?.id, near, notes)
    }
}

package enum EffortScale {
    private static let known = ["none", "minimal", "low", "medium", "high", "xhigh", "max"]

    package static func levels(_ models: [ModelOption]) -> [String] {
        var scale: [String] = []
        for model in models {
            for (i, level) in model.efforts.enumerated() where !scale.contains(level) {
                let after = i > 0 ? scale.firstIndex(of: model.efforts[i - 1]).map { $0 + 1 } : nil
                scale.insert(level, at: after ?? 0)
            }
        }
        guard scale.allSatisfy(known.contains) else { return scale }
        return scale.sorted { (known.firstIndex(of: $0) ?? 0) < (known.firstIndex(of: $1) ?? 0) }
    }

    package static func fallback(_ current: String?, offered: [String], scale: [String]) -> String? {
        guard let current, !offered.isEmpty else { return nil }
        if offered.contains(current) { return current }
        let rank = { (level: String) in scale.firstIndex(of: level) ?? Int.max }
        let sorted = offered.sorted { rank($0) < rank($1) }
        guard let at = scale.firstIndex(of: current) else { return sorted[0] }
        return sorted.last { rank($0) < at } ?? sorted[0]
    }

    package static func step(_ current: String?, by delta: Int, offered: [String], scale: [String]) -> String? {
        let indices = scale.indices.filter { offered.contains(scale[$0]) }
        guard !indices.isEmpty else { return nil }
        guard let current, let at = scale.firstIndex(of: current) else { return scale[indices[0]] }
        let next = delta > 0 ? indices.first { $0 > at } : indices.last { $0 < at }
        return next.map { scale[$0] } ?? (offered.contains(current) ? current : scale[indices[0]])
    }

    package static func nearest(_ stop: Int, offered: [String], scale: [String]) -> String? {
        let indices = scale.indices.filter { offered.contains(scale[$0]) }
        return indices.min { abs($0 - stop) < abs($1 - stop) || (abs($0 - stop) == abs($1 - stop) && $0 < $1) }.map { scale[$0] }
    }

    package static func name(_ level: String) -> String {
        level == "xhigh" ? "Extra high" : level.capitalized
    }
}

package enum PickerSpot: Hashable {
    case chip(row: Int, column: Int)
    case effort
    case fast
    case row(Int)
}

package struct ModelPickerGrid {
    package let rows: [Int]
    package var effort = true
    package var fast = false

    package init(rows: [Int], effort: Bool = true, fast: Bool = false) {
        self.rows = rows
        self.effort = effort
        self.fast = fast
    }

    package enum Move { case left, right, up, down }

    package func move(_ spot: PickerSpot, _ move: Move) -> PickerSpot {
        guard !rows.isEmpty else { return below(spot) }
        switch (spot, move) {
        case (.chip(let row, let column), .left):
            return .chip(row: row, column: max(column - 1, 0))
        case (.chip(let row, let column), .right):
            return .chip(row: row, column: min(column + 1, max(count(row) - 1, 0)))
        case (.chip(let row, let column), .up):
            let up = max(row - 1, 0)
            return .chip(row: up, column: min(column, max(count(up) - 1, 0)))
        case (.chip(let row, let column), .down):
            guard row + 1 < rows.count else { return below(spot) }
            return .chip(row: row + 1, column: min(column, max(count(row + 1) - 1, 0)))
        case (.effort, .up):
            return .chip(row: rows.count - 1, column: 0)
        case (.effort, .down):
            return fast ? .fast : .effort
        case (.effort, _):
            return .effort
        case (.fast, .up):
            return effort ? .effort : .chip(row: rows.count - 1, column: 0)
        case (.fast, _):
            return .fast
        case (.row, _):
            return .chip(row: 0, column: 0)
        }
    }

    private func below(_ spot: PickerSpot) -> PickerSpot { effort ? .effort : fast ? .fast : spot }

    private func count(_ row: Int) -> Int { row >= 0 && row < rows.count ? rows[row] : 0 }
}
