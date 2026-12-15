import AgentHostProtocol
import Foundation

// One-off model calls: upstream's `ext-model-responses`, an `x-` extension
// that is not generated into the Swift package. The app sends
// `x-createModelResponse` for an `x-model-response:/<id>` channel it chose,
// subscribes to it, and the host streams the answer as `x-modelResponse/*`
// actions, which the package hands over as `StateAction.unknown`. The reducer
// below is a port of the extension's `reducer.ts`.
//
// Discovery is `_meta` on the root channel: a model that can answer carries
// `x-modelResponses`, a model only for such calls `x-isHidden`, and an agent
// may recommend one for small jobs as `x-utilityModel`.

nonisolated enum ModelResponsesMeta {
    static let modelResponses = "x-modelResponses"
    static let isHidden = "x-isHidden"
    static let utilityModel = "x-utilityModel"
    static let channelScheme = "x-model-response"
    static let createMethod = "x-createModelResponse"
}

extension SessionModelInfo {
    /// Whether the host can run a one-off call on this model.
    var answersModelResponses: Bool { meta?[ModelResponsesMeta.modelResponses] != nil }
    /// A model only for one-off calls, kept out of the model pickers.
    var isHidden: Bool { (meta?[ModelResponsesMeta.isHidden]?.value as? Bool) == true }
}

extension AgentInfo {
    /// The models a person picks from (not the hidden utility ones).
    var pickableModels: [SessionModelInfo] { models.filter { !$0.isHidden } }

    /// The model to use for a small job: the agent's recommendation, else
    /// the first model that can answer one-off calls.
    var utilityModel: ModelSelection? {
        if let raw = meta?[ModelResponsesMeta.utilityModel],
           let data = try? JSONEncoder().encode(raw),
           let selection = try? JSONDecoder().decode(ModelSelection.self, from: data) {
            return selection
        }
        return models.first(where: \.answersModelResponses).map { ModelSelection(id: $0.id) }
    }
}

/// A streaming one-off answer, as the app shows it.
nonisolated struct ModelResponse: Equatable, Sendable {
    nonisolated struct Part: Equatable, Sendable {
        var kind: String
        var id: String?
        var content: String
    }

    enum Status: Equatable, Sendable {
        case running
        case completed(reason: String)
        case failed(message: String)
    }

    var parts: [Part] = []
    var status: Status = .running

    var isFinal: Bool { status != .running }

    /// The answer's text, its markdown parts in order.
    var text: String {
        parts.filter { $0.kind == "markdown" }.map(\.content).joined(separator: "\n\n")
    }

    /// From a subscribe snapshot's raw state (`{parts, lifecycle}`).
    init(state raw: Any?) {
        guard let state = raw as? [String: Any] else { return }
        parts = (state["parts"] as? [Any] ?? []).compactMap(Self.part)
        if let lifecycle = state["lifecycle"] as? [String: Any] { status = Self.status(lifecycle) }
    }

    init() {}

    /// `reducer.ts`: parts append, deltas and reasoning extend a part by id,
    /// and nothing streams into a finished response; a lifecycle change
    /// always applies.
    mutating func apply(_ action: [String: Any]) {
        switch action["type"] as? String {
        case "x-modelResponse/part":
            guard !isFinal, let part = (action["part"]).flatMap(Self.part) else { return }
            parts.append(part)
        case "x-modelResponse/delta":
            append(kind: "markdown", action)
        case "x-modelResponse/reasoning":
            append(kind: "reasoning", action)
        case "x-modelResponse/lifecycleChanged":
            if let lifecycle = action["lifecycle"] as? [String: Any] { status = Self.status(lifecycle) }
        default:
            break
        }
    }

    private mutating func append(kind: String, _ action: [String: Any]) {
        guard !isFinal, let id = action["partId"] as? String, let content = action["content"] as? String,
              let index = parts.firstIndex(where: { $0.kind == kind && $0.id == id }) else { return }
        parts[index].content += content
    }

    private static func part(_ raw: Any) -> Part? {
        guard let part = raw as? [String: Any], let kind = part["kind"] as? String else { return nil }
        return Part(kind: kind, id: part["id"] as? String, content: part["content"] as? String ?? "")
    }

    private static func status(_ lifecycle: [String: Any]) -> Status {
        switch lifecycle["status"] as? String {
        case "completed":
            return .completed(reason: lifecycle["reason"] as? String ?? "endTurn")
        case "failed":
            let error = lifecycle["error"] as? [String: Any]
            return .failed(message: error?["message"] as? String ?? "The model call failed.")
        default:
            return .running
        }
    }
}

nonisolated struct CreateModelResponseParams: Encodable, Sendable {
    nonisolated struct TextPart: Encodable, Sendable {
        var kind = "text"
        var text: String
    }

    nonisolated struct ModelMessage: Encodable, Sendable {
        var role: String
        var parts: [TextPart]
    }

    nonisolated struct Requester: Encodable, Sendable {
        var kind = "client"
        var id: String
        var displayName: String?
    }

    var channel: String
    var provider: String
    var model: ModelSelection
    var messages: [ModelMessage]
    var toolMode = "none"
    var maxOutputTokens: Int?
    var requester: Requester?
}

/// `x-createModelResponse` answers `{}`.
nonisolated struct CreateModelResponseResult: Codable, Sendable {}

// MARK: - Summaries

nonisolated enum ChatSummaryPrompt {
    static let system = """
    You summarize a conversation between a person and a coding agent for that \
    person, who is catching up on a phone. In a few short markdown bullets say: \
    what they asked for, what the agent did, where it stands now, and anything \
    waiting on them (a question, an approval, a failure). Name files and \
    commands where they matter. No preamble.
    """

    /// The chat as plain text for the model, newest last, cut to the last
    /// `limit` characters so a long chat stays within a small model's window.
    static func transcript(of chat: ChatState, limit: Int = 24_000) -> String {
        var lines: [String] = []
        for turn in chat.turns {
            lines.append("Person: \(turn.message.text)")
            let reply = turn.responseParts.compactMap(Self.text).joined(separator: "\n")
            if !reply.isEmpty { lines.append("Agent: \(reply)") }
        }
        if let active = chat.activeTurn {
            lines.append("Person: \(active.message.text)")
            let reply = active.responseParts.compactMap(Self.text).joined(separator: "\n")
            lines.append("Agent (still working): \(reply)")
        }
        let text = lines.joined(separator: "\n\n")
        return text.count > limit ? "…" + String(text.suffix(limit)) : text
    }

    /// Every tool-call state carries `toolName`; the package has no shared
    /// accessor, so read it from the encoded state.
    private static func toolName(_ state: ToolCallState) -> String? {
        guard let data = try? JSONEncoder().encode(state),
              let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return dict["toolName"] as? String
    }

    private static func text(_ part: ResponsePart) -> String? {
        switch part {
        case .markdown(let p): return p.content
        case .toolCall(let p): return toolName(p.toolCall).map { "[tool: \($0)]" }
        default: return nil
        }
    }
}

extension AppStore {
    /// The agent and model a summary of the current chat would use, if the
    /// host can answer one-off calls for this session's agent.
    var summaryModel: (provider: String, model: ModelSelection)? {
        guard let provider = currentChat?.provider ?? currentSession?.provider,
              let agent = agents.first(where: { $0.provider == provider }),
              let model = agent.utilityModel else { return nil }
        return (provider, model)
    }

    /// Start summarizing the current chat. Returns the response channel,
    /// whose state streams into ``modelResponses``.
    func summarizeCurrentChat() async -> String? {
        guard let chat = currentChat, let (provider, model) = summaryModel else { return nil }
        let uri = "\(ModelResponsesMeta.channelScheme):/\(UUID().uuidString.lowercased())"
        modelResponses[uri] = ModelResponse()
        let params = CreateModelResponseParams(
            channel: uri,
            provider: provider,
            model: model,
            messages: [
                .init(role: "system", parts: [.init(text: ChatSummaryPrompt.system)]),
                .init(role: "user", parts: [.init(text: ChatSummaryPrompt.transcript(of: chat))]),
            ],
            maxOutputTokens: 800,
            requester: .init(id: "ahp-client-ios.summary", displayName: "Summarize chat")
        )
        do {
            // Pipelined, as the extension allows: the host reserves the
            // channel on create and starts the call once we subscribe.
            let connection = connection
            async let created: CreateModelResponseResult = connection.request(
                method: ModelResponsesMeta.createMethod, params: params
            )
            async let snapshot = connection.subscribe(resource: uri)
            _ = try await created
            if let snapshot = try await snapshot, case .unknown(let raw) = snapshot.state {
                let fresh = ModelResponse(state: raw.value)
                // Keep anything that streamed in ahead of the snapshot.
                if modelResponses[uri]?.parts.isEmpty ?? true { modelResponses[uri] = fresh }
            }
            return uri
        } catch {
            modelResponses[uri]?.status = .failed(message: error.localizedDescription)
            return uri
        }
    }

    /// Stop a response (best effort) and forget it.
    func releaseModelResponse(_ uri: String) async {
        modelResponses[uri] = nil
        try? await connection.unsubscribe(resource: uri)
    }

    /// Route a streamed `x-modelResponse/*` action. Returns whether `channel`
    /// was one of ours.
    func applyModelResponseAction(_ action: StateAction, channel: String) -> Bool {
        guard modelResponses[channel] != nil else { return false }
        if case .unknown(let raw) = action, let dict = raw.value as? [String: Any] {
            modelResponses[channel]?.apply(dict)
        }
        return true
    }
}
