import AgentHostProtocol
import Foundation
import Testing
@testable import AHPApp

/// A session URI is client-chosen, and every real host here names sessions
/// `<provider>:/<uuid>`. The package keeps such a snapshot `.unknown`; the app
/// reads it as the kind it subscribed to.
struct SnapshotKindTests {
    private func snapshot(resource: String, state: String) throws -> Snapshot {
        let json = #"{"resource":"\#(resource)","fromSeq":3,"state":\#(state)}"#
        return try JSONDecoder().decode(Snapshot.self, from: Data(json.utf8))
    }

    private let sessionState = #"""
    {"resource":"claude:/s1","provider":"claude","title":"Hello","status":1,
     "lifecycle":"ready","activeClients":[],"chats":[]}
    """#

    @Test func aProviderSchemeSessionIsUnknownToThePackage() throws {
        let snap = try snapshot(resource: "claude:/s1", state: sessionState)
        guard case .unknown = snap.state else {
            Issue.record("expected the package to keep \(snap.state) unknown")
            return
        }
    }

    @Test func itDecodesAsTheSubscribedKind() throws {
        let snap = try snapshot(resource: "claude:/s1", state: sessionState).resolved(as: .session)
        guard case .session(let state) = snap.state else {
            Issue.record("expected a session, got \(snap.state)")
            return
        }
        #expect(state.title == "Hello")
        #expect(snap.fromSeq == 3)
    }

    @Test func aStateThatIsNotThatKindStaysUnknown() throws {
        let snap = try snapshot(resource: "claude:/s1", state: #"{"x":1}"#).resolved(as: .session)
        guard case .unknown = snap.state else {
            Issue.record("expected unknown, got \(snap.state)")
            return
        }
    }

    @Test func anUnknownKindLeavesItAlone() throws {
        let snap = try snapshot(resource: "claude:/s1", state: sessionState).resolved(as: nil)
        guard case .unknown = snap.state else {
            Issue.record("expected unknown, got \(snap.state)")
            return
        }
    }

    /// What ahp-host's echo provider actually sent on 2026-12-14 for a session
    /// made by ahp-client, and for its default chat (working directory
    /// replaced with a placeholder).
    private let echoHostSnapshots = #"""
    {"session":{"resource":"echo:/a00ed38e-774b-4056-9f82-3a149955a7e1","state":{"provider":"echo","title":"Hello from the smoke test","status":1,"lifecycle":"ready","activeClients":[],"chats":[{"resource":"ahp-chat:/00105662-9517-48b0-b977-bd6abbb1cd47","title":"New Chat","status":1,"modifiedAt":"2026-12-15T02:36:51.886Z"}],"workingDirectories":["file:///Users/me/project"],"defaultChat":"ahp-chat:/00105662-9517-48b0-b977-bd6abbb1cd47"},"fromSeq":13},"chat":{"resource":"ahp-chat:/00105662-9517-48b0-b977-bd6abbb1cd47","state":{"resource":"ahp-chat:/00105662-9517-48b0-b977-bd6abbb1cd47","title":"New Chat","status":1,"modifiedAt":"2026-12-15T02:36:51.886Z","turns":[{"id":"26a21414-c24e-47b1-a732-1080c0c39798","startedAt":"2026-12-15T02:36:51.842Z","duration":44,"message":{"text":"Hello from the smoke test","origin":{"kind":"user"}},"responseParts":[{"kind":"markdown","id":"md-434e6928-2ec2-4866-8f7b-3e9024e2804a","content":"You said: Hello from the smoke test"}],"usage":{"inputTokens":6,"outputTokens":6},"state":"complete"}]},"fromSeq":13}}
    """#

    @MainActor @Test func aRealHostsSessionAndChatLoadIntoTheStore() throws {
        struct Pair: Decodable { let session: Snapshot; let chat: Snapshot }
        let pair = try JSONDecoder().decode(Pair.self, from: Data(echoHostSnapshots.utf8))
        let store = AppStore(connection: AHPConnection(clientId: "test"))

        store.applySnapshot(pair.session, as: .session)
        store.applySnapshot(pair.chat, as: .chat)

        let session = try #require(store.sessions[pair.session.resource])
        #expect(session.title == "Hello from the smoke test")
        let chat = try #require(store.chats[pair.chat.resource])
        #expect(chat.turns.count == 1)
        #expect(chat.turns.first?.responseParts.isEmpty == false)
    }
}

