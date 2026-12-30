import AgentHostProtocol
import SwiftUI

/// Shows all sessions for a given working directory folder.
struct FolderSessionsView: View {
    @Environment(AppStore.self) private var store
    let folderPath: String
    @Binding var navigationPath: [String]

    private var displayName: String {
        if folderPath.isEmpty { return "Default" }
        return folderPath.split(separator: "/").last.map(String.init) ?? folderPath
    }

    /// Every session not archived.
    private var active: [SessionSummary] {
        AppStore.sessions(store.sessionSummaries, archived: false)
    }

    /// Top-level sessions of this folder; delegated ones nest under their parent.
    private var sessions: [SessionSummary] {
        AppStore.topLevel(active).filter { summary in
            let wd = summary.workingDirectory ?? ""
            if folderPath.isEmpty {
                return wd.isEmpty
            }
            return wd == folderPath
        }
    }

    // Group sessions by time within the folder
    private var groupedByTime: [(group: SessionTimeGroup, sessions: [SessionSummary])] {
        var buckets: [SessionTimeGroup: [SessionSummary]] = [:]
        for summary in sessions {
            let group = SessionTimeGroup.group(for: summary.modifiedAt)
            buckets[group, default: []].append(summary)
        }
        return SessionTimeGroup.allCases.compactMap { group in
            guard let sessions = buckets[group], !sessions.isEmpty else { return nil }
            return (group, sessions)
        }
    }

    var body: some View {
        List {
            if sessions.isEmpty {
                Text("No sessions in this folder")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 28)
                    .listRowSeparator(.hidden)
            } else {
                ForEach(groupedByTime, id: \.group) { group, sessions in
                    Section {
                        ForEach(sessions, id: \.resource) { summary in
                            ForEach(SessionTreeRow.rows(for: summary, in: active)) { row in
                                SessionListButton(
                                    row: row,
                                    showFolder: false,
                                    agentName: store.agentLabel(for: row.summary),
                                    navigationPath: $navigationPath
                                )
                            }
                        }
                    } header: {
                        Text(group.title).modifier(SessionSectionHeaderStyle())
                    }
                }
            }
        }
        .listStyle(.plain)
        .listSectionSpacing(0)
        .navigationTitle(displayName)
        .navigationBarTitleDisplayMode(.inline)
    }
}
