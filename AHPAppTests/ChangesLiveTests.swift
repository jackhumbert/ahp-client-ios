import AgentHostProtocol
import Foundation
import Testing
@testable import AHPApp

/// Reviewing edits against a real ahp-host whose agent proposes them
/// (`scripts/edit_host.py`). Off unless a host is named:
///
///     ../ahp-py/.venv/bin/python scripts/edit_host.py &
///     TEST_RUNNER_AHP_LIVE_EDIT_HOST=127.0.0.1:4394 xcodebuild test \
///       -only-testing:AHPAppTests/ChangesLiveTests …
private let liveEditHost = ProcessInfo.processInfo.environment["AHP_LIVE_EDIT_HOST"]

@Suite(.serialized, .enabled(if: liveEditHost != nil))
@MainActor
struct ChangesLiveTests {
    private func until(_ what: String, seconds: Double = 10, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            if Date() > deadline { Issue.record("timed out waiting for \(what)"); throw CancellationError() }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    /// The call waiting for approval in the open chat, if any.
    private func waiting(_ store: AppStore) -> ToolCallState? {
        (store.currentChat?.activeTurn?.responseParts ?? []).lazy.compactMap { part -> ToolCallState? in
            guard case .toolCall(let call) = part, case .pendingConfirmation = call.toolCall else { return nil }
            return call.toolCall
        }.first
    }

    private func answer(_ store: AppStore, approve: Bool) async throws {
        let call = try #require(waiting(store))
        let turn = try #require(store.currentChat?.activeTurn?.id)
        if approve {
            await store.approveToolCall(toolCallId: call.toolCallId, turnId: turn)
        } else {
            await store.denyToolCall(toolCallId: call.toolCallId, turnId: turn)
        }
    }

    @Test func proposedEditsCanBeReadAndAnOpenChangesetFollowsTheAgent() async throws {
        let store = AppStore()
        let server = ServerConfiguration(name: "Live", host: try #require(liveEditHost))
        store.servers = [server]
        store.selectedServerId = server.id
        await store.connect()
        try #require(store.connectionState == .connected)
        await store.createSession(provider: "fakeedit")
        try await until("the chat") { store.currentChat != nil }
        #expect(store.currentChangesets.isEmpty)
        await store.sendMessage("go")

        // Before approving: the whole diff can be read.
        try await until("the first proposal") { waiting(store) != nil }
        let first = try #require(waiting(store))
        let edit = try #require(EditedFile.proposed(by: first).first)
        #expect(edit.change == .edited)
        guard case .lines(let lines) = try await store.diff(of: edit) else {
            Issue.record("expected a line diff")
            return
        }
        #expect((lines.added, lines.removed) == (edit.added, edit.removed))
        #expect(lines.hunks.count == 2)
        try await answer(store, approve: true)

        // While the changeset is open, the next edit appears in it.
        try await until("the changeset") { !store.currentChangesets.isEmpty }
        let uri = try #require(store.currentChangesets.first?.uriTemplate)
        try await store.openChangeset(uri: uri)
        #expect(store.changesets[uri]?.files.count == 1)
        try await until("the second proposal") { waiting(store) != nil }
        let second = try #require(waiting(store))
        let written = try #require(EditedFile.proposed(by: second).first)
        #expect(written.change == .created)
        try await answer(store, approve: true)
        try await until("the second file") { store.changesets[uri]?.files.count == 2 }

        // Its files open too, and closing it stops the updates.
        for file in try #require(store.changesets[uri]?.files) {
            let edited = try #require(EditedFile(file))
            guard case .lines = try await store.diff(of: edited) else {
                Issue.record("expected a line diff for \(file.id)")
                return
            }
        }
        await store.closeChangeset(uri: uri)
        #expect(store.changesets[uri] == nil)

        if let session = store.selectedSessionURI { await store.disposeSession(uri: session) }
        await store.disconnect()
    }

    @Test func contentTheHostDoesNotHaveIsAnErrorNotAnEmptyFile() async throws {
        let store = AppStore()
        let server = ServerConfiguration(name: "Live", host: try #require(liveEditHost))
        store.servers = [server]
        store.selectedServerId = server.id
        await store.connect()
        let side = FileEditSide(uri: "file:///a", content: ContentRef(uri: "ahp-changeset-content:/gone"))
        let file = try #require(EditedFile(before: side, after: nil, stats: nil))
        await #expect(throws: (any Error).self) { try await store.diff(of: file) }
        await store.disconnect()
    }
}
