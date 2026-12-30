import AgentHostProtocol
import Foundation

/// Which kind of channel the app subscribed to, so a snapshot can be read as
/// that kind whatever its URI looks like.
///
/// Since upstream `d85281d6` the package picks a snapshot's state type from the
/// resource's URI scheme (`ahp-session:`, `ahp-chat:` …) and keeps any other
/// scheme as `.unknown`. Session URIs are client-chosen, and ahp-host,
/// ahp-gateway, ahp-client, VS Code and this app all name them
/// `<provider>:/<uuid>` — so every real session snapshot arrives `.unknown`.
/// The app knows what it subscribed to; it decodes the raw state as that.
/// See `docs/deferred-upstream.md` §5.
enum ChannelKind {
    case session, chat, terminal, changeset
}

extension Snapshot {
    /// This snapshot with an `.unknown` state decoded as `kind`. A state the
    /// package already typed is returned unchanged, as is one that does not
    /// decode as `kind`.
    func resolved(as kind: ChannelKind?) -> Snapshot {
        guard case .unknown(let raw) = state, let kind else { return self }
        do {
            let data = try JSONEncoder().encode(raw)
            let decoder = JSONDecoder()
            var copy = self
            switch kind {
            case .session: copy.state = .session(try decoder.decode(SessionState.self, from: data))
            case .chat: copy.state = .chat(try decoder.decode(ChatState.self, from: data))
            case .terminal: copy.state = .terminal(try decoder.decode(TerminalState.self, from: data))
            case .changeset: copy.state = .changeset(try decoder.decode(ChangesetState.self, from: data))
            }
            return copy
        } catch {
            print("[AHP] snapshot for \(resource) does not decode as \(kind): \(error)")
            return self
        }
    }
}
