import AgentTools

extension Chat {
    nonisolated package var shortID: String { ShortID.of(id) }
    var arsenalShort: String { hostKey.map { ShortID.of($0) } ?? shortID }
}
