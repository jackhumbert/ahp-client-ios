import AgentHostProtocol
import Foundation
import Testing
@testable import AHPApp

@MainActor
struct EditedFileTests {
    private func side(_ uri: String, content: String = "content:/1") -> FileEditSide {
        FileEditSide(uri: uri, content: ContentRef(uri: content))
    }

    @Test func whatHappenedComesFromWhichVersionsExist() {
        let stats = FileEditDiffStats(added: 2, removed: 0)
        #expect(EditedFile(before: side("file:///a"), after: side("file:///a"), stats: stats)?.change == .edited)
        #expect(EditedFile(before: side("file:///a"), after: side("file:///b"), stats: stats)?.change == .renamed(from: "file:///a"))
        #expect(EditedFile(before: side("file:///a"), after: nil, stats: stats)?.change == .deleted)
        #expect(EditedFile(before: nil, after: side("file:///a"), stats: stats)?.change == .created)
        #expect(EditedFile(before: nil, after: nil, stats: stats) == nil)
    }

    /// The protocol omits `before` for in-place edits too, so without counts
    /// saying nothing was removed it is not called a new file.
    @Test func aMissingEarlierVersionIsNotTakenForANewFile() {
        #expect(EditedFile(before: nil, after: side("file:///a"), stats: nil)?.change == .newVersionOnly)
        let removed = FileEditDiffStats(added: 2, removed: 1)
        #expect(EditedFile(before: nil, after: side("file:///a"), stats: removed)?.change == .newVersionOnly)
        #expect(FileDiff.make(change: .newVersionOnly, before: nil, after: Data("a\nb".utf8)) == .newVersion(["a", "b"]))
    }

    @Test func contentThatHasNoLineDiffSaysWhy() {
        #expect(FileDiff.make(change: .edited, before: Data([0xFF, 0xFE]), after: Data("a".utf8)) == .binary)
        #expect(FileDiff.make(change: .edited, before: Data("a\0".utf8), after: Data("a".utf8)) == .binary)
        #expect(FileDiff.make(change: .edited, before: Data("a\r\n".utf8), after: Data("a\n".utf8)) == .whitespaceOnly)
        #expect(FileDiff.make(change: .edited, before: Data("a".utf8), after: Data("a".utf8)) == .unchanged)
        // An empty new file has no lines, and nothing about its line endings changed.
        #expect(FileDiff.make(change: .created, before: nil, after: Data()) == .unchanged)
    }

    @Test func onlyChangesetsWithoutVariablesAreOffered() {
        func changeset(_ uri: String) -> Changeset { Changeset(label: uri, uriTemplate: uri, changeKind: "session") }
        let chat = [changeset("cs:/chat"), changeset("cs:/turn/{turnId}")]
        let session = [changeset("cs:/session"), changeset("cs:/chat")]
        #expect(ChangesetCatalogue.openable(chat: chat, session: session).map(\.uriTemplate) == ["cs:/chat", "cs:/session"])
        #expect(ChangesetCatalogue.openable(chat: nil, session: nil).isEmpty)
    }

    // MARK: - Accepting and rejecting a result

    private let sessionURI = "claude:/s1"
    private let chatURI = "ahp-chat:/c1"

    /// A store whose open chat has one call waiting for its result to be accepted.
    private func storeAwaitingResult() throws -> AppStore {
        let session = #"""
        {"resource":"claude:/s1","state":{"provider":"claude","title":"T","status":24,"lifecycle":"ready",
         "activeClients":[],"defaultChat":"ahp-chat:/c1",
         "chats":[{"resource":"ahp-chat:/c1","title":"C","status":24,"modifiedAt":"2026-01-01T00:00:00.000Z"}]},"fromSeq":1}
        """#
        let chat = #"""
        {"resource":"ahp-chat:/c1","state":{"resource":"ahp-chat:/c1","title":"C","status":24,
         "modifiedAt":"2026-01-01T00:00:00.000Z","turns":[],
         "activeTurn":{"id":"t1","startedAt":"2026-01-01T00:00:00.000Z",
          "message":{"text":"go","origin":{"kind":"user"}},
          "responseParts":[{"kind":"toolCall","toolCall":{"toolCallId":"call","toolName":"Fetch","displayName":"Fetch",
           "invocationMessage":"Fetching","success":true,"pastTenseMessage":"Fetched","confirmed":"not-needed",
           "status":"pending-result-confirmation"}}]}},"fromSeq":1}
        """#
        let store = AppStore(connection: AHPConnection(clientId: "test"))
        store.applySnapshot(try JSONDecoder().decode(Snapshot.self, from: Data(session.utf8)), as: .session)
        store.applySnapshot(try JSONDecoder().decode(Snapshot.self, from: Data(chat.utf8)), as: .chat)
        store.selectedSessionURI = sessionURI
        return store
    }

    private func call(in store: AppStore) throws -> ToolCallState {
        let parts = try #require(store.chats[chatURI]?.activeTurn?.responseParts)
        guard case .toolCall(let part) = try #require(parts.first) else {
            throw CocoaError(.coderValueNotFound)
        }
        return part.toolCall
    }

    @Test func rejectingAResultCancelsTheCall() async throws {
        let store = try storeAwaitingResult()
        guard case .pendingResultConfirmation = try call(in: store) else {
            Issue.record("the call should start out waiting")
            return
        }
        await store.confirmToolCallResult(toolCallId: "call", turnId: "t1", approved: false)
        guard case .cancelled(let state) = try call(in: store) else {
            Issue.record("expected cancelled, got \(try call(in: store))")
            return
        }
        #expect(state.reason == .resultDenied)
    }

    @Test func acceptingAResultCompletesTheCall() async throws {
        let store = try storeAwaitingResult()
        await store.confirmToolCallResult(toolCallId: "call", turnId: "t1", approved: true)
        guard case .completed = try call(in: store) else {
            Issue.record("expected completed, got \(try call(in: store))")
            return
        }
    }
}
