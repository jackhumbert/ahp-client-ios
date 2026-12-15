import AgentHostProtocol
import SwiftUI

/// The host's automations: what runs when, its recent runs, and a way to add
/// one. Shown only when the host advertises `InitializeResult.automations`.
struct AutomationsView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var creating = false

    private var entries: [AutomationEntry] {
        (store.automations?.entries ?? []).sorted {
            $0.definition.title.localizedCaseInsensitiveCompare($1.definition.title) == .orderedAscending
        }
    }

    var body: some View {
        NavigationStack {
            List {
                if store.automations == nil {
                    HStack {
                        ProgressView()
                        Text("Loading automations…").foregroundStyle(.secondary)
                    }
                } else if entries.isEmpty {
                    ContentUnavailableView(
                        "No Automations",
                        systemImage: "clock.arrow.circlepath",
                        description: Text("An automation sends a message to an agent by hand, once at a set time, or on a schedule.")
                    )
                }
                ForEach(entries, id: \.resource) { entry in
                    NavigationLink {
                        AutomationDetailView(resource: entry.resource, onOpenSession: { uri in
                            dismiss()
                            store.requestedSessionURI = uri
                        })
                    } label: {
                        AutomationRow(entry: entry)
                    }
                    .swipeActions(edge: .trailing) {
                        if entry.canRemove {
                            Button("Delete", role: .destructive) {
                                Task { await store.removeAutomation(entry.resource) }
                            }
                        }
                    }
                    .swipeActions(edge: .leading) {
                        if entry.canRun {
                            Button("Run", systemImage: "play.fill") {
                                Task { await store.runAutomation(entry.resource) }
                            }
                            .tint(.accentColor)
                        }
                    }
                }
            }
            .navigationTitle("Automations")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                if store.automationCapabilities?.create != nil {
                    ToolbarItem(placement: .primaryAction) {
                        Button("New Automation", systemImage: "plus") { creating = true }
                            .disabled(store.connectionState != .connected)
                    }
                }
            }
            .sheet(isPresented: $creating) {
                AutomationEditorView()
                    .environment(store)
            }
            .task { await store.subscribeAutomations() }
        }
    }
}

private struct AutomationRow: View {
    let entry: AutomationEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(entry.definition.title.isEmpty ? "Untitled" : entry.definition.title)
                    .font(.body.weight(.medium))
                if !entry.definition.enabled, !entry.definition.triggers.isEmpty {
                    Text("Off")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 6).padding(.vertical, 1)
                        .background(.quaternary, in: Capsule())
                }
            }
            Text(entry.whenText)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            if entry.definition.enabled, let next = entry.nextRunAt.flatMap(AHPTimestamp.date(from:)) {
                Text("Next \(next.formatted(.relative(presentation: .named)))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if let last = entry.runs.first {
                Text("Last run: \(last.lifecycle.statusText)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }
}

/// One automation: its message, when and where it runs, on/off, Run, and its
/// recent runs, each opening the session it used.
struct AutomationDetailView: View {
    let resource: String
    var onOpenSession: (String) -> Void

    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var confirmingDelete = false

    private var entry: AutomationEntry? {
        store.automations?.entries.first { $0.resource == resource }
    }

    var body: some View {
        Group {
            if let entry {
                Form {
                    Section("Message") {
                        Text(entry.definition.message.text)
                            .textSelection(.enabled)
                    }
                    Section {
                        LabeledContent("When", value: entry.whenText)
                        if let provider = entry.definition.session.provider {
                            LabeledContent("Agent", value: store.agentName(for: provider))
                        }
                        if let folder = entry.definition.session.workingDirectories?.first {
                            LabeledContent("Folder", value: FolderURI.name(folder))
                        }
                        LabeledContent("Each run", value: whereText(entry.definition.target))
                        if !entry.definition.triggers.isEmpty {
                            Toggle("On", isOn: Binding(
                                get: { entry.definition.enabled },
                                set: { on in Task { await store.setAutomation(resource, enabled: on) } }
                            ))
                            .disabled(!entry.canUpdate || store.connectionState != .connected)
                        }
                    } footer: {
                        if !entry.definition.triggers.isEmpty {
                            Text("Off stops it running on its own. You can still run it by hand.")
                        }
                    }
                    if entry.canRun {
                        Section {
                            Button("Run Now", systemImage: "play.fill") {
                                Task { await store.runAutomation(resource) }
                            }
                            .disabled(store.connectionState != .connected)
                        }
                    }
                    Section("Recent Runs") {
                        if entry.runs.isEmpty {
                            Text("It hasn't run yet.").foregroundStyle(.secondary)
                        }
                        ForEach(entry.runs, id: \.resource) { run in
                            Button {
                                if let session = run.primarySession { onOpenSession(session) }
                            } label: {
                                RunRow(run: run)
                            }
                            .disabled(run.primarySession == nil)
                        }
                    }
                    if entry.canRemove {
                        Section {
                            Button("Delete Automation", role: .destructive) { confirmingDelete = true }
                        }
                    }
                }
                .navigationTitle(entry.definition.title.isEmpty ? "Automation" : entry.definition.title)
                .navigationBarTitleDisplayMode(.inline)
                .confirmationDialog("Delete this automation?", isPresented: $confirmingDelete, titleVisibility: .visible) {
                    Button("Delete", role: .destructive) {
                        Task {
                            await store.removeAutomation(resource)
                            dismiss()
                        }
                    }
                } message: {
                    Text("Its sessions stay. It can't be undone.")
                }
            } else {
                ContentUnavailableView("Deleted", systemImage: "trash")
            }
        }
    }

    private func whereText(_ target: AutomationTarget?) -> String {
        switch target {
        case nil, .newSession?: "A new session"
        case .previousSession?: "The previous run's session"
        case .chat?: "The same chat"
        case .unknown?: "Host-defined"
        }
    }
}

private struct RunRow: View {
    let run: AutomationRunSummary

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(run.lifecycle.statusText)
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                if let date = AHPTimestamp.date(from: run.lifecycle.createdAt) {
                    Text(date.formatted(date: .abbreviated, time: .shortened))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            if case .manual = run.origin {
                Text("By hand").font(.caption).foregroundStyle(.secondary)
            }
            if !run.lifecycle.isFinished {
                ProgressView()
            }
        }
    }
}
