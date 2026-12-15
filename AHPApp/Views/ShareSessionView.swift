import SwiftUI

/// Who a session you own is shared with, and sharing it with someone else
/// (the ahp-py `sessionSharing` extension; see `Store/SessionSharing.swift`).
struct ShareSessionView: View {
    let sessionURI: String
    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    @State private var newKind: SessionGrantee.Kind = .principal
    @State private var newId = ""
    @State private var newLevel: SessionShareLevel = .view
    @State private var working = false
    @State private var error: String?

    private var grants: [SessionGrant] {
        if case .owner(let grants)? = store.sessionSharing[sessionURI] {
            return grants.sorted { ($0.grantee.kind.rawValue, $0.grantee.id) < ($1.grantee.kind.rawValue, $1.grantee.id) }
        }
        return []
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if grants.isEmpty {
                        Text("Only you can see this session.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(grants, id: \.grantee) { grant in
                        GrantRow(grant: grant) { level in
                            apply(grant.grantee, level)
                        }
                        .swipeActions {
                            Button("Stop Sharing", role: .destructive) {
                                apply(grant.grantee, nil)
                            }
                        }
                    }
                } header: {
                    Text("Shared With")
                } footer: {
                    Text("**View** lets them read the session. **Drive** also lets them send messages, steer and answer. Settings, sharing and deleting stay yours.")
                }

                Section("Share With") {
                    Picker("Share with", selection: $newKind) {
                        Text("Person").tag(SessionGrantee.Kind.principal)
                        Text("Group").tag(SessionGrantee.Kind.group)
                    }
                    .pickerStyle(.segmented)
                    TextField(newKind == .principal ? "Their sign-in name" : "Group name", text: $newId)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Picker("Access", selection: $newLevel) {
                        Text("View").tag(SessionShareLevel.view)
                        Text("Drive").tag(SessionShareLevel.drive)
                    }
                    Button("Share") {
                        let id = newId.trimmingCharacters(in: .whitespacesAndNewlines)
                        apply(SessionGrantee(kind: newKind, id: id), newLevel) {
                            newId = ""
                        }
                    }
                    .disabled(working || newId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }

                if let error {
                    Section {
                        Text(error).foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("Share Session")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .task { await store.refreshSharing(for: sessionURI) }
            .refreshable { await store.refreshSharing(for: sessionURI) }
        }
    }

    private func apply(_ grantee: SessionGrantee, _ level: SessionShareLevel?, then done: @escaping () -> Void = {}) {
        working = true
        error = nil
        Task {
            error = await store.share(sessionURI, with: grantee, level: level)
            working = false
            if error == nil { done() }
        }
    }
}

private struct GrantRow: View {
    let grant: SessionGrant
    let onChange: (SessionShareLevel) -> Void

    var body: some View {
        Picker(selection: Binding(get: { grant.level }, set: onChange)) {
            Text("View").tag(SessionShareLevel.view)
            Text("Drive").tag(SessionShareLevel.drive)
        } label: {
            Label(grant.grantee.id, systemImage: grant.grantee.kind == .group ? "person.3" : "person")
        }
    }
}
