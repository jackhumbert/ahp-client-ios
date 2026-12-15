import AgentHostProtocol
import Foundation
import Testing
@testable import AHPApp

/// The Automations screen's store calls against a real ahp-host with
/// automations (`scripts/automation_host.py`). Off unless a host is named:
///
///     ../ahp-py/.venv/bin/python scripts/automation_host.py &
///     TEST_RUNNER_AHP_LIVE_AUTOMATION_HOST=127.0.0.1:4399 xcodebuild test \
///       -only-testing:AHPAppTests/AutomationsLiveTests …
private let liveAutomationHost = ProcessInfo.processInfo.environment["AHP_LIVE_AUTOMATION_HOST"]

@Suite(.serialized, .enabled(if: liveAutomationHost != nil))
@MainActor
struct AutomationsLiveTests {

    private func connectedStore() async throws -> AppStore {
        let store = AppStore()
        let server = ServerConfiguration(name: "Live", host: try #require(liveAutomationHost))
        store.servers = [server]
        store.selectedServerId = server.id
        await store.connect()
        try #require(store.connectionState == .connected)
        try #require(store.automationCapabilities?.oneTime != nil)
        await store.subscribeAutomations()
        try #require(store.automations != nil)
        return store
    }

    private func until(_ what: String, seconds: Double = 10, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            if Date() > deadline { Issue.record("timed out waiting for \(what)"); throw CancellationError() }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private func definition(_ title: String, when: AutomationWhen, target: AutomationWhere = .newSession) -> AutomationDefinition {
        AutomationDefinition(
            title: title,
            message: Message(text: "ping from \(title)", origin: MessageOrigin(kind: .automation)),
            session: AutomationSessionTemplate(provider: "echo"),
            enabled: true,
            triggers: when.triggers,
            target: target.target
        )
    }

    private func entry(_ store: AppStore, titled title: String) -> AutomationEntry? {
        store.automations?.entries.first { $0.definition.title == title }
    }

    @Test func createRunDisableAndDelete() async throws {
        let store = try await connectedStore()
        let title = "live-\(UUID().uuidString.prefix(8))"

        #expect(try await store.validateAutomation(definition(title, when: .manual)) == [])
        await store.createAutomation(definition(title, when: .manual))
        try await until("the entry") { entry(store, titled: title) != nil }
        let created = try #require(entry(store, titled: title))
        #expect(created.whenText == "Manual")
        #expect(created.canRun && created.canRemove && created.canUpdate)

        let run = try #require(await store.runAutomation(created.resource))
        try await until("a finished run") {
            entry(store, titled: title)?.runs.first { $0.resource == run }?.lifecycle.isFinished == true
        }
        let finished = try #require(entry(store, titled: title)?.runs.first { $0.resource == run })
        #expect(finished.lifecycle.statusText == "Done")
        #expect(finished.primarySession != nil)

        await store.setAutomation(created.resource, enabled: false)
        try await until("disabled") { entry(store, titled: title)?.definition.enabled == false }

        await store.removeAutomation(created.resource)
        try await until("removed") { entry(store, titled: title) == nil }
        #expect(store.errorMessage == nil)
        await store.disconnect()
    }

    @Test func aDailyScheduleAndAOneTimeRunGetANextRun() async throws {
        let store = try await connectedStore()
        let daily = "live-daily-\(UUID().uuidString.prefix(8))"
        await store.createAutomation(definition(
            daily,
            when: .schedule(expression: AutomationCron.daily(hour: 9, minute: 30), timeZone: "America/New_York")
        ))
        try await until("the daily entry") { entry(store, titled: daily)?.nextRunAt != nil }
        #expect(entry(store, titled: daily)?.whenText == "Daily at 9:30")

        let once = "live-once-\(UUID().uuidString.prefix(8))"
        let at = Date().addingTimeInterval(3600)
        await store.createAutomation(definition(once, when: .once(at)))
        try await until("the one-time entry") { entry(store, titled: once)?.nextRunAt != nil }
        let next = try #require(entry(store, titled: once)?.nextRunAt.flatMap(AHPTimestamp.date(from:)))
        #expect(abs(next.timeIntervalSince(at)) < 1)

        for title in [daily, once] {
            if let resource = entry(store, titled: title)?.resource { await store.removeAutomation(resource) }
        }
        await store.disconnect()
    }

    @Test func theHostCatchesABadSchedule() async throws {
        let store = try await connectedStore()
        let problems = try #require(try await store.validateAutomation(
            definition("bad", when: .schedule(expression: "every tuesday", timeZone: "UTC"))
        ))
        #expect(problems.contains { $0.severity == .error })
        await store.disconnect()
    }

    @Test func sendLaterQueuesIntoAnExistingChat() async throws {
        let store = try await connectedStore()
        // A session with a chat to target.
        let sessionURI = "echo:/\(UUID().uuidString.lowercased())"
        try await store.connection.createSession(params: CreateSessionParams(channel: sessionURI, provider: "echo"))
        await store.selectSession(uri: sessionURI)
        try await until("the default chat") { store.currentChatURI != nil && store.currentChat != nil }
        let chat = try #require(store.currentChatURI)

        let title = "live-later-\(UUID().uuidString.prefix(8))"
        await store.createAutomation(definition(title, when: .manual, target: .chat(session: sessionURI, chat: chat)))
        try await until("the entry") { entry(store, titled: title) != nil }
        let created = try #require(entry(store, titled: title))
        await store.runAutomation(created.resource)
        try await until("the message in the chat", seconds: 15) {
            store.chats[chat]?.turns.contains { $0.message.text == "ping from \(title)" } == true
        }
        await store.removeAutomation(created.resource)
        await store.disconnect()
    }
}
