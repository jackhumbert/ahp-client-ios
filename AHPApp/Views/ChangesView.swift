import AgentHostProtocol
import SwiftUI

/// Every file the open session's agent changed, as the host's changesets list
/// them, each opening its diff. Live while open: a file the agent edits
/// meanwhile updates here.
struct ChangesView: View {
    let changesets: [Changeset]

    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var chosen: String?
    @State private var error: String?

    private struct Source: Equatable {
        let uri: String?
        let connected: Bool
    }

    private var changeset: Changeset? {
        changesets.first { $0.uriTemplate == chosen } ?? changesets.first
    }

    private var state: ChangesetState? {
        changeset.flatMap { store.changesets[$0.uriTemplate] }
    }

    var body: some View {
        NavigationStack {
            Group {
                if let state {
                    list(state)
                } else if let error {
                    ContentUnavailableView(
                        "Can't load the changes",
                        systemImage: "exclamationmark.triangle",
                        description: Text(error)
                    )
                } else {
                    ProgressView()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .navigationTitle(changeset?.label ?? "Changes")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if changesets.count > 1 {
                    ToolbarItem(placement: .topBarLeading) {
                        Picker("Changes", selection: Binding(
                            get: { changeset?.uriTemplate ?? "" },
                            set: { chosen = $0 }
                        )) {
                            ForEach(changesets, id: \.uriTemplate) { Text($0.label).tag($0.uriTemplate) }
                        }
                        .pickerStyle(.menu)
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .task(id: Source(uri: changeset?.uriTemplate, connected: store.connectionState == .connected)) {
            guard let uri = changeset?.uriTemplate, store.connectionState == .connected else { return }
            do {
                error = nil
                try await store.openChangeset(uri: uri)
            } catch {
                guard !Task.isCancelled else { return }
                self.error = error.localizedDescription
            }
        }
        .onChange(of: changeset?.uriTemplate) { old, _ in
            if let old { Task { await store.closeChangeset(uri: old) } }
        }
        .onDisappear {
            if let uri = changeset?.uriTemplate { Task { await store.closeChangeset(uri: uri) } }
        }
    }

    @ViewBuilder
    private func list(_ state: ChangesetState) -> some View {
        let files = state.files.compactMap { EditedFile($0) }
        if case .error = state.status {
            ContentUnavailableView(
                "The host couldn't work out the changes",
                systemImage: "exclamationmark.triangle",
                description: Text(state.error?.message ?? "")
            )
        } else if files.isEmpty {
            if case .computing = state.status {
                ProgressView("Working out the changes…")
            } else {
                ContentUnavailableView("No changes", systemImage: "checkmark.circle")
            }
        } else {
            List {
                Section {
                    ForEach(files) { file in
                        NavigationLink {
                            DiffView(file: file)
                        } label: {
                            EditedFileLabel(file: file, showsFolder: true)
                        }
                    }
                } header: {
                    HStack {
                        Text(files.count == 1 ? "1 file" : "\(files.count) files")
                        Spacer()
                        LineCounts(added: total(files.map(\.added)), removed: total(files.map(\.removed)))
                    }
                } footer: {
                    if let description = changeset?.description {
                        Text(description)
                    }
                }
            }
        }
    }

    /// The sum, or nil if any file's count is unknown: a partial total would
    /// read as the whole.
    private func total(_ counts: [Int?]) -> Int? {
        counts.reduce(0) { sum, count in
            guard let sum, let count else { return nil }
            return sum + count
        }
    }
}
