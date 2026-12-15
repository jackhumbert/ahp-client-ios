import AgentHostProtocol
import Foundation

/// The automation catalogue (`ahp-automations://`): durable definitions that
/// start or continue a session by hand or from a schedule. The app subscribes
/// only while the Automations screen is open, and only on a host that
/// advertises `InitializeResult.automations`.
nonisolated enum AutomationsChannel {
    static let uri = "ahp-automations://"
}

/// When an automation runs, as the editor offers it.
nonisolated enum AutomationWhen: Equatable, Sendable {
    /// Only when someone taps Run.
    case manual
    /// Once, at this time (`automations.oneTime`).
    case once(Date)
    /// On a five-field cron schedule in a time zone.
    case schedule(expression: String, timeZone: String)

    var triggers: [AutomationTrigger] {
        let id = "t1"
        switch self {
        case .manual:
            return []
        case .once(let date):
            return [.oneTime(AutomationOneTimeTrigger(id: id, kind: .oneTime, runAt: AHPTimestamp.string(from: date)))]
        case .schedule(let expression, let timeZone):
            return [.schedule(AutomationScheduleTrigger(
                id: id,
                kind: .schedule,
                schedule: AutomationSchedule(expression: expression, timeZone: timeZone)
            ))]
        }
    }
}

/// Where each run sends its message, as the editor offers it.
nonisolated enum AutomationWhere: Hashable, Sendable {
    /// A new session per run (the default).
    case newSession
    /// Keep going in the session the previous run used (`targets.previousSession`).
    case previousSession
    /// Into one existing chat (`targets.chat`).
    case chat(session: String, chat: String)

    var target: AutomationTarget? {
        switch self {
        case .newSession:
            return nil
        case .previousSession:
            return .previousSession(AutomationPreviousSessionTarget(kind: .previousSession))
        case .chat(let session, let chat):
            return .chat(AutomationChatTarget(kind: .chat, session: session, chat: chat))
        }
    }
}

extension AutomationEntry {
    var allows: Set<String> {
        Set(operations.map { op in
            switch op {
            case .update: "update"
            case .remove: "remove"
            case .run: "run"
            case .unknown(let raw): raw
            }
        })
    }

    var canRun: Bool { allows.contains("run") }
    var canUpdate: Bool { allows.contains("update") }
    var canRemove: Bool { allows.contains("remove") }

    /// A one-line description of when it runs.
    var whenText: String {
        let triggers = definition.triggers
        if triggers.isEmpty { return "Manual" }
        return triggers.map { trigger in
            switch trigger {
            case .schedule(let t):
                return AutomationCron.describe(t.schedule.expression) ?? "\(t.schedule.expression) (\(t.schedule.timeZone))"
            case .oneTime(let t):
                guard let date = AHPTimestamp.date(from: t.runAt) else { return "Once" }
                return "Once, \(date.formatted(date: .abbreviated, time: .shortened))"
            case .event(let t):
                return t.title
            }
        }.joined(separator: " · ")
    }
}

extension AutomationRunLifecycle {
    var statusText: String {
        switch self {
        case .pending: "Waiting"
        case .running: "Running"
        case .completed: "Done"
        case .failed(let f): "Failed: \(f.error.message)"
        case .cancelled: "Cancelled"
        }
    }

    var isFinished: Bool {
        switch self {
        case .pending, .running: false
        case .completed, .failed, .cancelled: true
        }
    }

    var createdAt: String {
        switch self {
        case .pending(let l): l.createdAt
        case .running(let l): l.createdAt
        case .completed(let l): l.createdAt
        case .failed(let l): l.createdAt
        case .cancelled(let l): l.createdAt
        }
    }
}

/// The cron presets the editor offers, and a plain reading of the ones it made.
nonisolated enum AutomationCron {
    /// `minute hour * * *`
    static func daily(hour: Int, minute: Int) -> String { "\(minute) \(hour) * * *" }
    /// `minute hour * * 1-5`
    static func weekdays(hour: Int, minute: Int) -> String { "\(minute) \(hour) * * 1-5" }
    /// `minute * * * *`
    static func hourly(minute: Int) -> String { "\(minute) * * * *" }

    /// "Daily at 9:00", "Weekdays at 9:00", "Hourly at :15", or nil for any
    /// other expression.
    static func describe(_ expression: String) -> String? {
        let f = expression.split(separator: " ").map(String.init)
        guard f.count == 5, f[2] == "*", f[3] == "*", let minute = Int(f[0]) else { return nil }
        if f[1] == "*", f[4] == "*" { return String(format: "Hourly at :%02d", minute) }
        guard let hour = Int(f[1]) else { return nil }
        let time = String(format: "%d:%02d", hour, minute)
        switch f[4] {
        case "*": return "Daily at \(time)"
        case "1-5": return "Weekdays at \(time)"
        default: return nil
        }
    }
}

// MARK: - Store

extension AppStore {
    /// Subscribe to the catalogue (once per connection). The snapshot arrives
    /// through ``applySnapshot(_:as:)``.
    func subscribeAutomations() async {
        guard automationCapabilities != nil, automations == nil,
              connectionState == .connected else { return }
        do {
            if let snapshot = try await connection.subscribe(resource: AutomationsChannel.uri) {
                applySnapshot(snapshot)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Start a run now. Returns the run's resource.
    @discardableResult
    func runAutomation(_ resource: String) async -> String? {
        do {
            return try await connection.runAutomation(resource)
        } catch {
            errorMessage = error.localizedDescription
            return nil
        }
    }

    func setAutomation(_ resource: String, enabled: Bool) async {
        await dispatchAutomation(.automationUpdateRequested(AutomationUpdateRequestedAction(
            type: .automationUpdateRequested,
            resource: resource,
            changes: AutomationDefinitionPatch(enabled: enabled)
        )))
    }

    func removeAutomation(_ resource: String) async {
        await dispatchAutomation(.automationRemoved(AutomationRemovedAction(
            type: .automationRemoved,
            resource: resource
        )))
    }

    /// Ask the host to create `definition`. The host answers with
    /// `automation/set`, or a rejection whose reason lands in `errorMessage`.
    func createAutomation(_ definition: AutomationDefinition) async {
        await dispatchAutomation(.automationCreateRequested(AutomationCreateRequestedAction(
            type: .automationCreateRequested,
            resource: "ahp-automation:/\(UUID().uuidString.lowercased())",
            definition: definition
        )))
    }

    /// The host's problems with `definition`, when it can check one
    /// (`automations.validate`); `nil` when it can't.
    func validateAutomation(_ definition: AutomationDefinition) async throws -> [AutomationProblem]? {
        guard automationCapabilities?.validate != nil else { return nil }
        return try await connection.validateAutomation(definition).problems
    }

    private func dispatchAutomation(_ action: StateAction) async {
        do {
            try await connection.dispatchAction(action, channel: AutomationsChannel.uri)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

extension AHPConnection {
    func runAutomation(_ resource: String) async throws -> String {
        let result: RunAutomationResult = try await request(
            method: "runAutomation",
            params: RunAutomationParams(
                channel: AutomationsChannel.uri,
                automation: resource,
                requestId: UUID().uuidString
            )
        )
        return result.resource
    }

    func validateAutomation(_ definition: AutomationDefinition) async throws -> ValidateAutomationResult {
        try await request(
            method: "validateAutomation",
            params: ValidateAutomationParams(channel: AutomationsChannel.uri, definition: definition)
        )
    }
}
