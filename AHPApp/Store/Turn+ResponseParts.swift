import AgentHostProtocol

extension Turn {
    /// The turn's response. A deferred turn (spec 1.2.0) has none until the
    /// host materializes it; ahp-host never defers one, so in practice this
    /// is always the materialized turn's parts.
    var responseParts: [ResponsePart] {
        if case .materialized(let turn) = self { return turn.responseParts }
        return []
    }
}
