import AgentTools

extension Chat {
    nonisolated package var shortID: String { ShortID.of(id) }
}
