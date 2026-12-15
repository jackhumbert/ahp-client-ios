import AgentHostProtocol
import Foundation
import Testing
@testable import AHPApp

/// The app's port of `ext-model-responses`' `reducer.ts`, and discovery.
struct ModelResponseReducerTests {
    @Test func partsAppendAndDeltasExtendTheirPart() {
        var r = ModelResponse(state: ["parts": [], "lifecycle": ["status": "running"]])
        r.apply(["type": "x-modelResponse/part", "part": ["kind": "markdown", "id": "m1", "content": "Hel"]])
        r.apply(["type": "x-modelResponse/delta", "partId": "m1", "content": "lo"])
        r.apply(["type": "x-modelResponse/part", "part": ["kind": "reasoning", "id": "r1", "content": "hm"]])
        r.apply(["type": "x-modelResponse/reasoning", "partId": "r1", "content": "m"])
        r.apply(["type": "x-modelResponse/delta", "partId": "nope", "content": "x"])
        #expect(r.text == "Hello")
        #expect(r.parts.last?.content == "hmm")
        #expect(r.status == .running)
    }

    @Test func nothingStreamsIntoAFinishedResponse() {
        var r = ModelResponse()
        r.apply(["type": "x-modelResponse/part", "part": ["kind": "markdown", "id": "m1", "content": "Done"]])
        r.apply(["type": "x-modelResponse/lifecycleChanged", "lifecycle": ["status": "completed", "reason": "endTurn"]])
        r.apply(["type": "x-modelResponse/delta", "partId": "m1", "content": " more"])
        r.apply(["type": "x-modelResponse/part", "part": ["kind": "markdown", "id": "m2", "content": "x"]])
        #expect(r.text == "Done")
        #expect(r.status == .completed(reason: "endTurn"))
    }

    @Test func aFailureCarriesItsMessage() {
        var r = ModelResponse()
        r.apply(["type": "x-modelResponse/lifecycleChanged",
                 "lifecycle": ["status": "failed", "error": ["errorType": "rateLimited", "message": "Slow down"]]])
        #expect(r.status == .failed(message: "Slow down"))
    }

    @Test func hiddenModelsLeaveThePickerAndTheUtilityModelIsRead() throws {
        let json = #"""
        {"provider":"echo","displayName":"Echo","description":"",
         "models":[{"id":"echo-1","provider":"echo","name":"Echo 1","_meta":{"x-modelResponses":{}}},
                   {"id":"echo-mini","provider":"echo","name":"Mini","_meta":{"x-modelResponses":{},"x-isHidden":true}}],
         "_meta":{"x-utilityModel":{"id":"echo-mini"}}}
        """#
        let agent = try JSONDecoder().decode(AgentInfo.self, from: Data(json.utf8))
        #expect(agent.pickableModels.map(\.id) == ["echo-1"])
        #expect(agent.utilityModel?.id == "echo-mini")
    }
}

private let liveHost = ProcessInfo.processInfo.environment["AHP_LIVE_HOST"]

/// A summary from a real ahp-host's echo agent. Off unless a host is named:
///
///     ../ahp-py/.venv/bin/python -m ahp_host --port 4331 &
///     TEST_RUNNER_AHP_LIVE_HOST=127.0.0.1:4331 xcodebuild test …
@Suite(.serialized, .enabled(if: liveHost != nil))
@MainActor
struct ModelResponsesLiveTests {
    @Test func summarizeStreamsAnAnswerAndReleasesTheChannel() async throws {
        let store = AppStore()
        let server = ServerConfiguration(name: "Live", host: try #require(liveHost))
        store.servers = [server]
        store.selectedServerId = server.id
        await store.connect()
        try #require(store.connectionState == .connected)

        let sessionURI = "echo:/\(UUID().uuidString.lowercased())"
        try await store.connection.createSession(params: CreateSessionParams(channel: sessionURI, provider: "echo"))
        await store.selectSession(uri: sessionURI)
        let deadline = Date().addingTimeInterval(10)
        while store.currentChat == nil, Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        await store.sendMessage("Rename the build script")
        while store.currentChat?.turns.isEmpty ?? true, Date() < deadline { try await Task.sleep(for: .milliseconds(50)) }
        try #require(store.currentChat?.turns.isEmpty == false)

        let model = try #require(store.summaryModel)
        #expect(model.provider == "echo")
        let agent = try #require(store.agents.first { $0.provider == "echo" })
        print("[live] utility model:", model.model.id, "pickable:", agent.pickableModels.map(\.id), "all:", agent.models.map(\.id))
        #expect(agent.models.contains { $0.id == model.model.id })

        let channel = try #require(await store.summarizeCurrentChat())
        while store.modelResponses[channel]?.isFinal == false, Date() < deadline.addingTimeInterval(10) {
            try await Task.sleep(for: .milliseconds(50))
        }
        let response = try #require(store.modelResponses[channel])
        guard case .completed = response.status else {
            Issue.record("expected completed, got \(response.status)")
            return
        }
        #expect(!response.text.isEmpty)
        print("[live] summary:", response.text.prefix(200))

        await store.releaseModelResponse(channel)
        #expect(store.modelResponses[channel] == nil)
        await store.disconnect()
    }
}
