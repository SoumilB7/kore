import Foundation

package enum SplitAxis: String, Codable, Sendable {
    case row, column

    package var other: SplitAxis { self == .row ? .column : .row }
}

package enum Share: Codable, Equatable, Sendable {
    case fraction(CGFloat)
    case pinned(CGFloat)

    package var fraction: CGFloat? {
        if case .fraction(let f) = self { return f }
        return nil
    }

    package var isPinned: Bool { fraction == nil }
}

package indirect enum Split<Leaf: Codable & Equatable & Sendable>: Codable, Equatable, Sendable {
    case leaf(Leaf)
    case split(SplitAxis, [Child])

    package struct Child: Codable, Equatable, Sendable {
        package var share: Share
        package var node: Split

        package init(_ share: Share, _ node: Split) {
            self.share = share
            self.node = node
        }
    }
}

package struct BoardTile: Codable, Equatable, Identifiable, Sendable {
    package let id: UUID

    package init(id: UUID = UUID()) { self.id = id }
}

package enum Swatch: String, Codable, CaseIterable, Sendable {
    case b200, b300, b400, b600, neutral
}

package struct BoardSection: Codable, Equatable, Identifiable, Sendable {
    package let id: UUID
    package var name: String
    package var swatch: Swatch?
    package var body: Split<BoardTile>?

    package init(id: UUID = UUID(), name: String, swatch: Swatch? = nil, body: Split<BoardTile>? = nil) {
        self.id = id
        self.name = name
        self.swatch = swatch
        self.body = body
    }

    package var tiles: [BoardTile] { body?.leaves ?? [] }
}

package struct Board: Codable, Equatable, Identifiable, Sendable {
    package let id: UUID
    package var name: String
    package var root: Split<BoardSection>

    package init(id: UUID = UUID(), name: String = "Board", root: Split<BoardSection>? = nil) {
        self.id = id
        self.name = name
        self.root = root ?? .leaf(BoardSection(name: "Section 1"))
    }
}

extension Split {
    package var leaves: [Leaf] {
        switch self {
        case .leaf(let leaf): [leaf]
        case .split(_, let children): children.flatMap(\.node.leaves)
        }
    }

    package func node(at path: [Int]) -> Split? {
        guard let first = path.first else { return self }
        guard case .split(_, let children) = self, children.indices.contains(first) else { return nil }
        return children[first].node.node(at: Array(path.dropFirst()))
    }

    package func path(where match: (Leaf) -> Bool) -> [Int]? {
        switch self {
        case .leaf(let leaf): return match(leaf) ? [] : nil
        case .split(_, let children):
            for (index, child) in children.enumerated() {
                if let rest = child.node.path(where: match) { return [index] + rest }
            }
            return nil
        }
    }

    package func mapLeaves(_ transform: (Leaf) -> Leaf) -> Split {
        switch self {
        case .leaf(let leaf): .leaf(transform(leaf))
        case .split(let axis, let children): .split(axis, children.map { Child($0.share, $0.node.mapLeaves(transform)) })
        }
    }

    package func replacing(at path: [Int], with node: Split) -> Split {
        guard let first = path.first else { return node }
        guard case .split(let axis, var children) = self, children.indices.contains(first) else { return self }
        children[first].node = children[first].node.replacing(at: Array(path.dropFirst()), with: node)
        return .split(axis, children)
    }

    package var isFlat: Bool {
        switch self {
        case .leaf: true
        case .split(let axis, let children): axis == .row && children.allSatisfy(\.node.isFlat)
        }
    }

    package func removing(at path: [Int], spread: Bool = false) -> Split? {
        guard let first = path.first else { return nil }
        guard case .split(let axis, var children) = self, children.indices.contains(first) else { return self }
        if path.count > 1 {
            if let rest = children[first].node.removing(at: Array(path.dropFirst()), spread: spread) {
                children[first].node = rest
                return Split.split(axis, children).normalized()
            }
            return removing(at: [first], spread: spread)
        }
        let removed = children.remove(at: first)
        let neighbour = max(first - 1, 0)
        if spread, let f = removed.share.fraction {
            let rest = children.compactMap(\.share.fraction).reduce(0, +)
            if rest > 0 {
                for index in children.indices {
                    if let g = children[index].share.fraction { children[index].share = .fraction(g * (rest + f) / rest) }
                }
            }
        } else if let f = removed.share.fraction, let g = children[neighbour].share.fraction {
            children[neighbour].share = .fraction(g + f)
        }
        if children.count == 1 { return children[0].node }
        return Split.split(axis, children).normalized()
    }

    package func inserting(_ new: Split, beside path: [Int], axis: SplitAxis, after: Bool) -> Split {
        if let index = path.last, case .split(let parentAxis, var children)? = node(at: Array(path.dropLast())), parentAxis == axis {
            let share: Share
            if let f = children[index].share.fraction {
                children[index].share = .fraction(f / 2)
                share = .fraction(f / 2)
            } else {
                let fractions = children.compactMap(\.share.fraction)
                share = .fraction(fractions.isEmpty ? 1 : fractions.reduce(0, +) / CGFloat(fractions.count))
            }
            children.insert(Child(share, new), at: after ? index + 1 : index)
            return replacing(at: Array(path.dropLast()), with: Split.split(axis, children).normalized())
        }
        guard let old = node(at: path) else { return self }
        let pair = after ? [Child(.fraction(0.5), old), Child(.fraction(0.5), new)] : [Child(.fraction(0.5), new), Child(.fraction(0.5), old)]
        var result = replacing(at: path, with: .split(axis, pair))
        if axis == .column, let index = path.last, case .split(let parentAxis, var children)? = result.node(at: Array(path.dropLast())),
            children[index].share.isPinned
        {
            children[index].share = .fraction(Self.averageFraction(children))
            result = result.replacing(at: Array(path.dropLast()), with: .split(parentAxis, children))
        }
        return result.normalized()
    }

    private static func averageFraction(_ children: [Child]) -> CGFloat {
        let fractions = children.compactMap(\.share.fraction)
        return fractions.isEmpty ? 1 : fractions.reduce(0, +) / CGFloat(fractions.count)
    }

    package func normalized() -> Split {
        guard case .split(let axis, let children) = self else { return self }
        var flat: [Child] = []
        for child in children {
            let node = child.node.normalized()
            if case .split(let inner, let grandchildren) = node, inner == axis, let f = child.share.fraction {
                let sum = grandchildren.compactMap(\.share.fraction).reduce(0, +)
                for grandchild in grandchildren {
                    let share = grandchild.share.fraction.map { Share.fraction(sum > 0 ? f * $0 / sum : f) } ?? grandchild.share
                    flat.append(Child(share, grandchild.node))
                }
            } else {
                flat.append(Child(child.share, node))
            }
        }
        if flat.count == 1 { return flat[0].node }
        let average = Self.averageFraction(flat)
        for index in flat.indices where flat[index].share.isPinned && (axis != .column || !flat[index].node.isFlat) {
            flat[index].share = .fraction(average)
        }
        let sum = flat.compactMap(\.share.fraction).reduce(0, +)
        if sum > 0 {
            for index in flat.indices {
                if let f = flat[index].share.fraction { flat[index].share = .fraction(f / sum) }
            }
        }
        return .split(axis, flat)
    }
}

package struct BoardHistory: Codable, Equatable, Sendable {
    package static let undoDepth = 100

    package private(set) var board: Board
    package private(set) var undoStack: [Board] = []
    private(set) var redoStack: [Board] = []

    package init(_ board: Board) { self.board = board }

    @discardableResult
    package mutating func apply(_ edit: (inout Board) -> Void) -> Bool {
        var next = board
        edit(&next)
        guard next != board else { return false }
        undoStack.append(board)
        if undoStack.count > Self.undoDepth { undoStack.removeFirst(undoStack.count - Self.undoDepth) }
        redoStack.removeAll()
        board = next
        return true
    }

    package var canUndo: Bool { !undoStack.isEmpty }
    package var canRedo: Bool { !redoStack.isEmpty }

    package mutating func undo() {
        guard let last = undoStack.popLast() else { return }
        redoStack.append(board)
        board = last
    }

    package mutating func redo() {
        guard let next = redoStack.popLast() else { return }
        undoStack.append(board)
        board = next
    }
}
