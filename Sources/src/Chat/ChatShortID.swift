import AgentTools

extension Chat {
    /// This chat's short id, as lists, notes and the agent channel give it (`ShortID`).
    nonisolated package var shortID: String { ShortID.of(id) }
}
