import AgentHostProtocol
import Foundation
import Testing
@testable import AHPApp

/// `/` and `@` suggestions from real hosts. Off unless some are named, comma
/// separated; the second here is a gateway whose hosts disagree about
/// triggers, so it advertises none:
///
///     ../ahp-py/.venv/bin/python scripts/completion_host.py &   # 4399
///     ../ahp-py/.venv/bin/python scripts/fake_bash_host.py &    # 4397, has none
///     ../ahp-py/.venv/bin/python scripts/local_gateway.py &     # 4396
///     TEST_RUNNER_AHP_LIVE_COMPLETION_HOSTS=127.0.0.1:4399,127.0.0.1:4396 xcodebuild test \
///       -only-testing:AHPAppTests/CompletionsLiveTests …
private let liveCompletionHosts = (ProcessInfo.processInfo.environment["AHP_LIVE_COMPLETION_HOSTS"] ?? "")
    .split(separator: ",").map(String.init)

@Suite(.serialized, .enabled(if: !liveCompletionHosts.isEmpty))
@MainActor
struct CompletionsLiveTests {
    private func until(_ what: String, seconds: Double = 10, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() {
            if Date() > deadline { Issue.record("timed out waiting for \(what)"); throw CancellationError() }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    @Test(arguments: liveCompletionHosts)
    func suggestionsAreOfferedTakenAndSent(host: String) async throws {
        let store = AppStore()
        let server = ServerConfiguration(name: "Live", host: host)
        store.servers = [server]
        store.selectedServerId = server.id
        await store.connect()
        try #require(store.connectionState == .connected)
        try await until("the agent") { store.agents.contains { $0.provider.contains("fakecomplete") } }
        let provider = try #require(store.agents.first { $0.provider.contains("fakecomplete") }?.provider)
        await store.createSession(provider: provider)
        try await until("the chat") { store.currentChat != nil }

        let completer = MessageCompleter()
        completer.retryDelays = [.milliseconds(100)]
        func type(_ text: String) async {
            completer.typed = TypedMessage(text: text, cursor: text.utf16.count)
            await completer.refresh(triggers: store.completionTriggers) { await store.completions(for: $0) }
        }

        // The first request is answered with nothing: the agent is starting.
        await type("/co")
        #expect(completer.items.map(\.insertText) == ["/code-review ", "/compact ", "/context "])
        let command = try #require(completer.items.first { $0.insertText == "/compact " })
        #expect(CompletionText(command).hint == "[instructions]")
        var message = try #require(completer.accept(command))
        #expect(message.text == "/compact ")

        await type(message.text + "👍🏽 keep @plan")
        let plan = try #require(completer.items.first)
        message = try #require(completer.accept(plan))
        #expect(message.text == "/compact 👍🏽 keep @\"notes/my plan.md\" ")

        // The host gets both back whole, each with the place it is at.
        await store.sendMessage(message.text, attachments: completer.take(for: message.text))
        try await until("the reply") { store.currentChat?.turns.count == 1 }
        let sent = try #require(store.currentChat?.turns.first?.message.attachments)
        #expect(sent.map(\.label) == ["/compact", "my plan.md"])
        guard case .resource(let file)? = sent.last else {
            Issue.record("expected a resource")
            return
        }
        #expect(file.meta?["test"]?.value as? String == "notes/my plan.md")
        #expect(file.range?.start == TextPosition(line: 0, character: 19))
        guard case .markdown(let reply)? = store.currentChat?.turns.first?.responseParts.first else {
            Issue.record("expected a reply")
            return
        }
        #expect(reply.content.contains("\"command\": \"compact\""))
        #expect(reply.content.contains("notes/my plan.md"))

        if let session = store.selectedSessionURI { await store.disposeSession(uri: session) }
        await store.disconnect()
    }
}
