import AgentHostProtocol
import Foundation

// Session sharing is an ahp-py extension (`ahp-py/sessionSharing`): behind an
// ahp-gateway a session belongs to whoever created it, and the owner can let
// another person, or everyone in a group, see it (`view`) or also prompt,
// steer and answer in it (`drive`). A stock AHP host never offers it.
//
// The capability flag rides in `InitializeResult._meta`, which the package's
// `MultiHostClient` does not keep, so the app asks `ahp-py/sessionGrants`
// instead. The answer says everything it needs about one session: the grants
// (you own it), `SessionNotFound` (it is someone else's, shared with you), or
// `MethodNotFound` (this host does not share sessions).

/// Who a session is shared with: one person, or every member of a group.
/// Ids are whatever the gateway's authenticator calls them.
nonisolated struct SessionGrantee: Codable, Hashable, Sendable {
    enum Kind: String, Codable, Sendable, CaseIterable {
        case principal, group
    }
    var kind: Kind
    var id: String
}

/// What a grantee may do. `view` reads; `drive` also prompts, steers, answers
/// and approves. Settings, sharing and deleting stay the owner's.
nonisolated enum SessionShareLevel: String, Codable, Sendable, CaseIterable {
    case view, drive
}

nonisolated struct SessionGrant: Codable, Hashable, Sendable {
    var grantee: SessionGrantee
    var level: SessionShareLevel
}

/// What this connection may do with sharing on one session.
nonisolated enum SessionSharing: Equatable, Sendable {
    /// The host does not support sharing (or has not answered yet).
    case unsupported
    /// Someone else owns it and shared it with you.
    case sharedWithYou
    /// You own it; these are its grants.
    case owner([SessionGrant])

    var isOwner: Bool {
        if case .owner = self { return true }
        return false
    }
}

nonisolated enum SessionSharingMethod {
    static let share = "ahp-py/shareSession"
    static let grants = "ahp-py/sessionGrants"
}

nonisolated struct ShareSessionParams: Encodable, Sendable {
    var channel: String
    var grantee: SessionGrantee
    /// `nil` revokes; encoded as JSON `null`, which the host requires.
    var level: SessionShareLevel?

    enum CodingKeys: String, CodingKey { case channel, grantee, level }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(channel, forKey: .channel)
        try container.encode(grantee, forKey: .grantee)
        if let level {
            try container.encode(level, forKey: .level)
        } else {
            try container.encodeNil(forKey: .level)
        }
    }
}

nonisolated struct SessionGrantsParams: Codable, Sendable {
    var channel: String
}

nonisolated struct SessionGrantsResult: Codable, Sendable {
    var grants: [SessionGrant]
}

/// `ahp-py/shareSession` answers `{}`.
nonisolated struct ShareSessionResult: Codable, Sendable {}
