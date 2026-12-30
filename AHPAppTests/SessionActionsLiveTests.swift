import AgentHostProtocol
import Foundation
import Testing
@testable import AHPApp

/// Renaming and archiving on real hosts. Off unless some are named, comma
/// separated; `scripts/local_gateway.py` puts a gateway in front of the first:
///
///     ../ahp-py/.venv/bin/python -m ahp_host --port 4399 &
///     ../ahp-py/.venv/bin/python scripts/fake_bash_host.py &    # 4397
///     ../ahp-py/.venv/bin/python scripts/local_gateway.py &     # 4396
///     TEST_RUNNER_AHP_LIVE_SESSION_HOSTS=127.0.0.1:4399,127.0.0.1:4396 xcodebuild test \
///       -only-testing:AHPAppTests/SessionActionsLiveTests …
private let liveSessionHosts = (ProcessInfo.processInfo.environment["AHP_LIVE_SESSION_HOSTS"] ?? "")
    .split(separator: ",").map(String.init)

@Suite(.serialized, .enabled(if: !liveSessionHosts.isEmpty))
@MainActor
struct SessionActionsLiveTests {
    private func until(_ what: String, seconds: Double = 10, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            if Date() > deadline { Issue.record("timed out waiting for \(what)"); throw CancellationError() }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private func connected(to host: String) async throws -> AppStore {
        let store = AppStore()
        let server = ServerConfiguration(name: "Live", host: host)
        store.servers = [server]
        store.selectedServerId = server.id
        await store.connect()
        try #require(store.connectionState == .connected)
        return store
    }

    @Test(arguments: liveSessionHosts)
    func aSessionIsRenamedAndArchivedOpenOrNot(host: String) async throws {
        let store = try await connected(to: host)
        try await until("an agent") { !store.agents.isEmpty }
        await store.createSession(provider: store.agents[0].provider)
        try await until("the chat") { store.currentChat != nil }
        let uri = try #require(store.selectedSessionURI)
        try await until("the session in the list") { store.sessionSummariesCache[uri] != nil }
        func title() -> String? { store.sessionSummaries.first { $0.resource == uri }?.title }

        // Open here.
        await store.renameSession(uri: uri, to: "  Open one ")
        try await until("the new title") { title() == "Open one" }
        await store.setArchived(true, uri: uri)
        try await until("the archived flag") { store.isArchived(uri) }

        // A message brings it back, and does not rename it.
        await store.sendMessage("hello")
        try await until("the session back") { !store.isArchived(uri) }
        try await until("the reply") { store.currentChat?.turns.count == 1 }
        #expect(title() == "Open one")

        // Only in the list there: another device, which never opened it.
        let other = try await connected(to: host)
        try await until("the session on the other device") { other.sessionSummariesCache[uri] != nil }
        #expect(other.sessions[uri] == nil)
        await other.renameSession(uri: uri, to: "From the list")
        await other.setArchived(true, uri: uri)
        for each in [store, other] {
            try await until("the change on both") {
                each.isArchived(uri) && each.sessionSummaries.first { $0.resource == uri }?.title == "From the list"
            }
            #expect(each.errorMessage == nil)
        }
        // It was followed only for the answer.
        try await until("the answer") { other.answersAwaitedForTesting == 0 }
        #expect(other.sessions[uri] == nil)

        // The host kept it: a fresh list says the same.
        await other.disconnect()
        let later = try await connected(to: host)
        try await until("the list") { later.sessionSummariesCache[uri] != nil }
        #expect(later.isArchived(uri))
        await later.setArchived(false, uri: uri)
        try await until("the session back") { !later.isArchived(uri) }
        await later.disconnect()

        await store.disposeSession(uri: uri)
        await store.disconnect()
    }
}
