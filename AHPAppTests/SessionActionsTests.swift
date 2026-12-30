import AgentHostProtocol
import Foundation
import Testing
@testable import AHPApp

/// Renaming and archiving sessions, and what the list then shows.
@MainActor
struct SessionActionsTests {
    private func session(
        _ id: String, status: SessionStatus = .idle, startedBy parent: String? = nil
    ) -> SessionSummary {
        var summary = SessionSummary(
            provider: "claude",
            title: id,
            status: status,
            resource: "claude:/\(id)",
            createdAt: "2026-01-01T00:00:00.000Z",
            modifiedAt: "2026-01-01T00:00:00.000Z"
        )
        if let parent {
            summary.origin = .unknown(AnyCodable([
                "kind": DelegationOrigin.kind, "session": "claude:/\(parent)", "chat": "c", "toolCallId": "t",
            ]))
        }
        return summary
    }

    private func store(_ sessions: SessionSummary...) -> AppStore {
        let store = AppStore()
        for session in sessions { store.sessionSummariesCache[session.resource] = session }
        return store
    }

    private func archived(_ value: Bool) -> StateAction {
        .sessionIsArchivedChanged(SessionIsArchivedChangedAction(type: .sessionIsArchivedChanged, isArchived: value))
    }

    private func renamed(_ title: String) -> StateAction {
        .sessionTitleChanged(SessionTitleChangedAction(type: .sessionTitleChanged, title: title))
    }

    // MARK: The list

    @Test func theListHoldsEitherActiveOrArchivedSessions() {
        let all = [session("a"), session("b", status: [.idle, .isArchived])]
        #expect(AppStore.sessions(all, archived: false).map(\.title) == ["a"])
        #expect(AppStore.sessions(all, archived: true).map(\.title) == ["b"])
    }

    @Test func delegatedSessionsGoWhereTheirParentIs() {
        let all = [
            session("parent", status: [.idle, .isArchived]),
            session("child", startedBy: "parent"),
            session("grandchild", startedBy: "child"),
            session("orphan", startedBy: "gone"),
            session("filed", status: [.idle, .isArchived], startedBy: "orphan"),
        ]
        #expect(AppStore.sessions(all, archived: true).map(\.title) == ["parent", "child", "grandchild", "filed"])
        #expect(AppStore.sessions(all, archived: false).map(\.title) == ["orphan"])
    }

    @Test func sessionsThatNameEachOtherAsParentDoNotHang() {
        let all = [session("a", startedBy: "b"), session("b", startedBy: "a")]
        #expect(AppStore.sessions(all, archived: false).count == 2)
    }

    @Test func losingTheOpenSessionNeverOpensAnArchivedOne() {
        let store = store(session("a", status: [.idle, .isArchived]))
        store.selectedSessionURI = "claude:/gone"
        store.handleNotification(.sessionRemoved(SessionRemovedParams(channel: "ahp-root://", session: "claude:/gone")))
        #expect(store.selectedSessionURI == nil)
    }

    // MARK: The host's answer

    @Test func anAcceptedChangeReachesTheList() {
        let uri = "claude:/a"
        let store = store(session("a", status: [.inProgress, .isRead]))
        store.handleAction(ActionEnvelope(channel: uri, action: archived(true), serverSeq: 1))
        store.handleAction(ActionEnvelope(channel: uri, action: renamed("Better"), serverSeq: 2))
        #expect(store.isArchived(uri))
        #expect(store.sessionSummaries.first?.title == "Better")
        // Only the one flag moved.
        #expect(store.sessionSummaries.first?.status == [.inProgress, .isRead, .isArchived])

        store.handleAction(ActionEnvelope(channel: uri, action: archived(false), serverSeq: 3))
        #expect(!store.isArchived(uri))
        #expect(store.sessionSummaries.first?.status == [.inProgress, .isRead])
    }

    @Test func aRefusedChangeDoesNotReachTheListAndSaysWhy() {
        let uri = "claude:/a"
        let store = store(session("a"))
        let mine = ActionOrigin(clientId: store.clientIdForTesting, clientSeq: 1)
        for action in [archived(true), renamed("Better")] {
            store.errorMessage = nil
            store.handleAction(ActionEnvelope(
                channel: uri, action: action, serverSeq: 1, origin: mine, rejectionReason: "rejected by policy"
            ))
            #expect(store.errorMessage == "The host refused that: rejected by policy")
        }
        #expect(!store.isArchived(uri))
        #expect(store.sessionSummaries.first?.title == "a")
    }
}
