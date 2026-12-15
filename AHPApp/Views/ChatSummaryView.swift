import AgentHostProtocol
import SwiftUI

/// A short summary of the current chat, written by the agent's utility model
/// in a one-off call (`ext-model-responses`). Nothing is added to the chat.
struct ChatSummaryView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var channel: String?

    private var response: ModelResponse? { channel.flatMap { store.modelResponses[$0] } }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if let response, !response.text.isEmpty {
                        MarkdownBlocksView(response.text)
                            .textSelection(.enabled)
                    }
                    switch response?.status {
                    case nil, .running?:
                        HStack(spacing: 8) {
                            ProgressView()
                            Text(response?.text.isEmpty == false ? "Writing…" : "Reading the chat…")
                                .foregroundStyle(.secondary)
                        }
                    case .failed(let message)?:
                        Label(message, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.red)
                    case .completed(let reason)?:
                        if reason == "maxOutputTokens" {
                            Text("Cut short at the length limit.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            }
            .navigationTitle("Summary")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
                if let model = store.summaryModel {
                    ToolbarItem(placement: .status) {
                        Text("\(store.agentName(for: model.provider)) · \(model.model.id)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .task {
                channel = await store.summarizeCurrentChat()
            }
            .onDisappear {
                if let channel { Task { await store.releaseModelResponse(channel) } }
            }
        }
    }
}
