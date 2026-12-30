import AgentHostProtocol
import Foundation

// Account quota is an ahp-py extension (`ahp-py/quota`): how much of the
// account an agent runs on is left, as opposed to the tokens one turn used. A
// host lists its sources and reads each on request; nothing is pushed, and
// reads are cached there for up to a minute. A stock AHP host never offers it.
//
// The flag is in `InitializeResult._meta`, but a gateway sets it only for the
// machines that were up at the handshake and does not repeat it on a
// reconnect. So behind a gateway the app offers the screen regardless, and the
// answer to `listQuotaSources` says whether there is anything to show.

nonisolated enum AccountQuotaMethod {
    static let metaKey = "ahp-py/quota"
    static let list = "ahp-py/listQuotaSources"
    static let read = "ahp-py/readQuota"
}

nonisolated struct ListQuotaSourcesParams: Codable, Sendable {}

nonisolated struct ReadQuotaParams: Codable, Sendable {
    var source: String
}

/// Something whose quota can be read: an agent's account on one machine.
nonisolated struct QuotaSource: Codable, Equatable, Identifiable, Sendable {
    struct Meta: Codable, Equatable, Sendable {
        /// The machine it is on, by its id in the gateway's list.
        var node: String?
        enum CodingKeys: String, CodingKey { case node = "ahp-gateway/node" }
    }

    /// Opaque, and from a gateway good only for the connection that listed it.
    var id: String
    /// The provider id, for a source an agent provides.
    var label: String?
    var meta: Meta?

    enum CodingKeys: String, CodingKey { case id, label, meta = "_meta" }
}

nonisolated struct ListQuotaSourcesResult: Codable, Sendable {
    var sources: [QuotaSource]
    /// A machine behind the gateway could not list its own.
    var incomplete: Bool?
}

nonisolated struct QuotaReading: Codable, Equatable, Sendable {
    struct Snapshot: Codable, Equatable, Sendable {
        var pools: [QuotaPool]
    }
    var snapshot: Snapshot
    /// When the host read it, which can be well after it was true.
    var receivedAt: String?
}

nonisolated struct QuotaPool: Codable, Equatable, Identifiable, Sendable {
    var poolId: String
    var label: String?
    var description: String?
    var meters: [QuotaMeter]

    var id: String { poolId }
}

/// One limit. Everything but the id is optional: a host leaves out what it
/// does not know, and the app must not show a missing number as zero.
nonisolated struct QuotaMeter: Codable, Equatable, Identifiable, Sendable {
    struct Meta: Codable, Equatable, Sendable {
        var observedAt: String?
        /// Why the meter has its status, as a sentence to show.
        var statusReason: String?
        enum CodingKeys: String, CodingKey {
            case observedAt = "ahp-py/observedAt"
            case statusReason = "ahp-py/statusReason"
        }
    }

    var meterId: String
    var label: String?
    var usedPercent: Double?
    var used: Double?
    var limit: Double?
    var remaining: Double?
    var unit: String?
    /// An ISO 8601 duration, such as `PT5H`.
    var window: String?
    var resetsAt: String?
    var status: String?
    var meta: Meta?

    enum CodingKeys: String, CodingKey {
        case meterId, label, usedPercent, used, limit, remaining, unit, window, resetsAt, status
        case meta = "_meta"
    }

    var id: String { meterId }

    /// Share of the limit used, 0...1, or nil when the host did not say enough.
    var usedFraction: Double? {
        if let usedPercent { return min(max(usedPercent / 100, 0), 1) }
        guard let limit, limit > 0 else { return nil }
        if let used { return min(max(used / limit, 0), 1) }
        if let remaining { return min(max(1 - remaining / limit, 0), 1) }
        return nil
    }

    var title: String {
        switch meterId {
        case "five_hour": return "5-hour limit"
        case "seven_day": return "Weekly limit"
        case "seven_day_opus": return "Weekly limit, Opus"
        case "seven_day_sonnet": return "Weekly limit, Sonnet"
        case "overage": return "Extra usage"
        default: break
        }
        if let label, !label.isEmpty { return label.prefix(1).uppercased() + label.dropFirst() }
        switch window {
        case "PT5H": return "5-hour limit"
        case "P7D": return "Weekly limit"
        default: return meterId
        }
    }

    /// The amount, as fully as the host gave it: "42% used", "3 of 10
    /// requests used", "7 credits left", or nil.
    var amount: String? {
        let number = { (value: Double) in value.formatted(.number.precision(.fractionLength(0...2))) }
        let suffix = unit.map { " \($0)" } ?? ""
        if let used, let limit { return "\(number(used)) of \(number(limit))\(suffix) used" }
        if let usedPercent { return "\(Int(usedPercent.rounded(.down)))% used" }
        if let remaining { return "\(number(remaining))\(suffix) left" }
        if let used { return "\(number(used))\(suffix) used" }
        return nil
    }

    enum Level: Equatable, Sendable { case ok, warning, exceeded }

    /// How close to the limit, from the host's word or else the numbers.
    var level: Level {
        switch status {
        case "exceeded": return .exceeded
        case "warning": return .warning
        case "ok": return .ok
        default:
            guard let usedFraction else { return .ok }
            return usedFraction >= 1 ? .exceeded : usedFraction >= 0.8 ? .warning : .ok
        }
    }

    /// Shown where there is no amount.
    var statusText: String? {
        switch status {
        case "ok": return "Within limit"
        case "warning": return "Near limit"
        case "exceeded": return "Limit reached"
        // The account does not have it, rather than having used it up.
        case "unavailable": return "Not available"
        default: return status
        }
    }

    var resetDate: Date? { resetsAt.flatMap(AHPTimestamp.date(from:)) }
    var observedDate: Date? { meta?.observedAt.flatMap(AHPTimestamp.date(from:)) }
}

/// One source with what reading it gave.
nonisolated struct AccountQuota: Equatable, Identifiable, Sendable {
    var source: QuotaSource
    /// Nil when the host could not read it, which includes an agent that only
    /// learns its limits by working and has not worked yet.
    var reading: QuotaReading?

    var id: String { source.id }
}

/// What asking the host for its quota gave.
nonisolated enum AccountQuotaResult: Equatable, Sendable {
    /// No machine here reports quota, or not to this connection.
    case unsupported
    case quotas([AccountQuota], incomplete: Bool)
}

extension AppStore {
    /// Whether to offer the Usage screen.
    var offersAccountQuota: Bool { declaresAccountQuota || !machines.isEmpty }

    /// List the sources and read them all. Always lists afresh: a gateway's
    /// ids do not outlive a connection.
    func fetchAccountQuota() async throws -> AccountQuotaResult {
        try await connection.accountQuota()
    }
}
