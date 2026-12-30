import AgentHostProtocol
import SwiftUI

private let healthyGreen = Color(.sRGB, red: 73/255, green: 210/255, blue: 123/255, opacity: 1)

// MARK: - Grouping Types

enum SessionGroupingMode: String, CaseIterable {
    case byTime
    case byFolder

    var title: String {
        switch self {
        case .byTime: "Date"
        case .byFolder: "Folder"
        }
    }
}

enum SessionTimeGroup: String, CaseIterable, Identifiable {
    case today, yesterday, lastWeek, older

    var id: String { rawValue }

    var title: String {
        switch self {
        case .today: "Today"
        case .yesterday: "Yesterday"
        case .lastWeek: "Last 7 Days"
        case .older: "Older"
        }
    }

    /// Groups a wire timestamp (ISO 8601 since spec 0.9.0). One that fails to
    /// parse lands in `.older` rather than being dropped.
    static func group(for timestamp: String) -> SessionTimeGroup {
        group(for: AHPTimestamp.date(from: timestamp) ?? .distantPast)
    }

    static func group(for date: Date) -> SessionTimeGroup {
        let now = Date()
        let calendar = Calendar.current
        let startOfToday = calendar.startOfDay(for: now)
        let startOfYesterday = calendar.date(byAdding: .day, value: -1, to: startOfToday)!
        let startOfWeek = calendar.date(byAdding: .day, value: -7, to: startOfToday)!

        if date >= startOfToday { return .today }
        if date >= startOfYesterday { return .yesterday }
        if date >= startOfWeek { return .lastWeek }
        return .older
    }
}

struct SessionFolderGroup: Identifiable, Hashable {
    let path: String
    let displayName: String

    var id: String { path }

    static func make(from workingDirectory: String?) -> SessionFolderGroup {
        guard let wd = workingDirectory, !wd.isEmpty else {
            return SessionFolderGroup(path: "", displayName: "Default")
        }
        // Extract last path component as display name
        let name = wd.split(separator: "/").last.map(String.init) ?? wd
        return SessionFolderGroup(path: wd, displayName: name)
    }
}

/// One row of the session list: a session and how deep it sits under the
/// session that delegated to it.
struct SessionTreeRow: Identifiable {
    let summary: SessionSummary
    let depth: Int

    var id: String { summary.resource }
    /// Leading space for a delegated session: its dot sits under its parent's title.
    var inset: CGFloat { CGFloat(depth) * 18 }

    /// `root`, then the sessions it delegated to (newest first), each followed
    /// by its own. A session is listed once, whatever the origins say.
    static func rows(for root: SessionSummary, in summaries: [SessionSummary]) -> [SessionTreeRow] {
        var seen: Set<String> = [root.resource]
        var rows = [SessionTreeRow(summary: root, depth: 0)]
        func visit(_ parent: SessionSummary, depth: Int) {
            for child in AppStore.delegatedSessions(of: parent.resource, in: summaries)
            where seen.insert(child.resource).inserted {
                rows.append(SessionTreeRow(summary: child, depth: depth))
                visit(child, depth: depth + 1)
            }
        }
        visit(root, depth: 1)
        return rows
    }
}

// MARK: - SidebarView

/// Sidebar listing sessions with a "New Session" button and connection controls.
struct SidebarView: View {
    @Environment(AppStore.self) private var store
    @Environment(\.colorScheme) private var colorScheme
    @Binding var navigationPath: [String]
    let onShowSettings: () -> Void

    @State private var searchText = ""
    @State private var showingAddServer = false
    @State private var showingNewSession = false
    @State private var newSessionDirectory: String?
    @State private var editingServer: ServerConfiguration?
    @State private var showingTunnels = false
    @State private var showingAutomations = false
    @State private var showingUsage = false
    /// The host's files, browsed from its root rather than a session's folder.
    @State private var browsingFiles = false
    @AppStorage("sessionGroupingMode") private var groupingMode: SessionGroupingMode = .byTime
    /// What the list is narrowed to, chosen in the filter menu.
    @State private var filter = SessionFilter()

    /// Every session the filter and search let through, delegated ones included.
    private var matchingSummaries: [SessionSummary] {
        matchingSummaries(archived: filter.archived)
    }

    private func matchingSummaries(archived: Bool) -> [SessionSummary] {
        var summaries = AppStore.sessions(store.sessionSummaries, archived: archived)
        if filter.isActive {
            let machines = store.machines
            summaries = summaries.filter { filter.matches($0, machines: machines) }
        }
        if searchText.isEmpty { return summaries }
        return summaries.filter {
            $0.title.localizedCaseInsensitiveContains(searchText)
            || $0.provider.localizedCaseInsensitiveContains(searchText)
            || store.agentLabel(for: $0).localizedCaseInsensitiveContains(searchText)
            || ($0.workingDirectory ?? "").localizedCaseInsensitiveContains(searchText)
        }
    }

    /// What the list shows at its top level. A delegated session hangs under
    /// its parent, but only when the parent passed the filter too: a search
    /// that matches just the child lists the child on its own.
    private var filteredSummaries: [SessionSummary] {
        AppStore.topLevel(matchingSummaries)
    }

    /// `summary` and the sessions it delegated to, indented by depth.
    private func nestedRows(_ summary: SessionSummary) -> [SessionTreeRow] {
        SessionTreeRow.rows(for: summary, in: matchingSummaries)
    }

    // Time-based grouping
    private var groupedByTime: [(group: SessionTimeGroup, sessions: [SessionSummary])] {
        var buckets: [SessionTimeGroup: [SessionSummary]] = [:]
        for summary in filteredSummaries {
            let group = SessionTimeGroup.group(for: summary.modifiedAt)
            buckets[group, default: []].append(summary)
        }
        return SessionTimeGroup.allCases.compactMap { group in
            guard let sessions = buckets[group], !sessions.isEmpty else { return nil }
            return (group, sessions)
        }
    }

    private static let maxSessionsPerFolder = 5

    // Folder-based grouping
    private var groupedByFolder: [(group: SessionFolderGroup, sessions: [SessionSummary], hasMore: Bool)] {
        var buckets: [String: (group: SessionFolderGroup, sessions: [SessionSummary])] = [:]
        for summary in filteredSummaries {
            let folder = SessionFolderGroup.make(from: summary.workingDirectory)
            if var existing = buckets[folder.path] {
                existing.sessions.append(summary)
                buckets[folder.path] = existing
            } else {
                buckets[folder.path] = (folder, [summary])
            }
        }
        return buckets.values
            .sorted { lhs, rhs in
                // ISO 8601 UTC strings order correctly as plain strings.
                let lhsTime = lhs.sessions.first?.modifiedAt ?? ""
                let rhsTime = rhs.sessions.first?.modifiedAt ?? ""
                return lhsTime > rhsTime
            }
            .map { group, sessions in
                // The page behind "Show More" has no archived sessions.
                let hasMore = !filter.archived && sessions.count > Self.maxSessionsPerFolder
                let truncated = hasMore ? Array(sessions.prefix(Self.maxSessionsPerFolder)) : sessions
                return (group, truncated, hasMore)
            }
    }

    var body: some View {
        VStack(spacing: 0) {
            if store.selectedServer == nil {
                // No server configured / selected
                VStack(spacing: 16) {
                    Spacer()
                    Image(systemName: "server.rack")
                        .font(.system(size: 48))
                        .foregroundStyle(.secondary)
                    Text("No Server Selected")
                        .font(.title3.weight(.semibold))
                    Text("Add a server to get started")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Button {
                        showingAddServer = true
                    } label: {
                        Label("Add Server", systemImage: "plus")
                    }
                    .buttonStyle(.borderedProminent)
                    Spacer()
                }
                .frame(maxWidth: .infinity)
            } else {
                List {
                    if store.connectionState != .connected {
                        ConnectionStatusRow(
                            state: store.connectionState,
                            stage: store.connectionStage,
                            serverName: store.selectedServer?.name
                        )
                        .listRowSeparator(.hidden)
                    }

                    if filter.isActive {
                        filterChips
                            .listRowSeparator(.hidden)
                    }

                    if filteredSummaries.isEmpty {
                        emptyState
                            .frame(maxWidth: .infinity)
                            .padding(.top, 28)
                            .listRowSeparator(.hidden)
                    } else {
                        switch groupingMode {
                        case .byTime:
                            ForEach(groupedByTime, id: \.group) { group, sessions in
                                sessionSection(title: group.title, sessions: sessions)
                            }
                        case .byFolder:
                            ForEach(groupedByFolder, id: \.group) { group, sessions, hasMore in
                                folderSection(group: group, sessions: sessions, hasMore: hasMore)
                            }
                        }
                    }

                    if !searchText.isEmpty, !filter.archived {
                        archivedMatches
                    }
                }
                .listStyle(.plain)
                .listSectionSpacing(0)
                .contentMargins(.top, 0, for: .scrollContent)
                .refreshable {
                    await store.refreshSessionSummaries()
                }

                if #available(iOS 26.0, *) {
                    // iOS 26: new session button lives in bottomBar toolbar
                } else {
                    newSessionFooter
                }
            }
        }
        .frame(minWidth: 220)
        .navigationTitle("")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(
            text: $searchText,
            placement: searchPlacement,
            prompt: "Search sessions"
        )
        .textInputAutocapitalization(.never)
        .disableAutocorrection(true)
        .toolbar {
            if #available(iOS 26.0, *) {
                DefaultToolbarItem(kind: .search, placement: .bottomBar)
                ToolbarItem(placement: .bottomBar) {
                    Button {
                        newSessionDirectory = nil
                        showingNewSession = true
                    } label: {
                        Label("New Session", systemImage: "plus")
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .frame(height: 50)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(colorScheme == .dark ? Color(red: 0.12, green: 0.13, blue: 0.18) : .black)
                    .foregroundStyle(.white)
                    .controlSize(.large)
                    .disabled(store.connectionState != .connected)
                }
            }
            ToolbarItem(placement: .navigationBarLeading) {
                if store.selectedServer != nil {
                    filterMenu
                }
            }
            ToolbarItem(placement: .principal) {
                serverSwitcherMenu
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                Menu {
                    Section {
                        Button(action: onShowSettings) {
                            Label("Settings", systemImage: "gearshape")
                        }
                    }

                    if store.selectedServer != nil {
                        Section {
                            if store.connectionState == .connected, store.defaultDirectory != nil {
                                Button {
                                    browsingFiles = true
                                } label: {
                                    Label("Browse Files", systemImage: "folder")
                                }
                            }
                            if store.connectionState == .connected, store.automationCapabilities != nil {
                                Button {
                                    showingAutomations = true
                                } label: {
                                    Label("Automations", systemImage: "clock.arrow.circlepath")
                                }
                            }
                            if store.connectionState == .connected, store.offersAccountQuota {
                                Button {
                                    showingUsage = true
                                } label: {
                                    Label("Usage", systemImage: "gauge.with.dots.needle.33percent")
                                }
                            }
                            Button {
                                Task {
                                    if store.connectionState == .connected {
                                        await store.disconnect()
                                    } else {
                                        await store.connect()
                                    }
                                }
                            } label: {
                                Label(
                                    store.connectionState == .connected ? "Disconnect" : "Connect",
                                    systemImage: store.connectionState == .connected ? "bolt.slash" : "bolt"
                                )
                            }
                        }
                    }

                    if let server = store.selectedServer {
                        Section {
                            Button {
                                editingServer = server
                            } label: {
                                Label("Edit Server", systemImage: "pencil")
                            }

                            Button(role: .destructive) {
                                store.deleteServer(id: server.id)
                            } label: {
                                Label("Delete Server", systemImage: "trash")
                            }
                        }
                    }
                } label: {
                    Label("More", systemImage: "ellipsis")
                }
            }
        }
        // Another server has other machines and agents.
        .onChange(of: store.selectedServerId) { filter = SessionFilter() }
        .sheet(isPresented: $showingAddServer) {
            AddServerView { server in
                store.addServer(server)
                store.selectServer(server.id)
            }
            .environment(store)
        }
        .sheet(item: $editingServer) { server in
            AddServerView(editingServer: server) { updated in
                store.updateServer(updated)
            }
            .environment(store)
        }
        .sheet(isPresented: $showingNewSession) {
            NavigationStack {
                AgentPicker(initialDirectory: newSessionDirectory) { provider, model, workingDirectory, config in
                    showingNewSession = false
                    Task {
                        await store.createSession(
                            provider: provider,
                            model: model,
                            workingDirectory: workingDirectory,
                            config: config
                        )
                    }
                }
                .navigationTitle("New Chat")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { showingNewSession = false }
                    }
                }
            }
            // Force fresh @State when switching between folder/non-folder creation
            .id(newSessionDirectory)
            .environment(store)
        }
        .sheet(isPresented: $browsingFiles) {
            // The host's own root: its default directory, or through a
            // gateway in front of several machines, the list of machines.
            if let root = store.defaultDirectory {
                FolderBrowserView(start: root)
                    .environment(store)
            }
        }
        .sheet(isPresented: $showingAutomations) {
            AutomationsView()
                .environment(store)
        }
        .sheet(isPresented: $showingUsage) {
            UsageView()
                .environment(store)
        }
        .sheet(isPresented: $showingTunnels) {
            NavigationStack {
                TunnelListView(onConnectToTunnel: { server in
                    showingTunnels = false
                    store.addServer(server)
                    // Find by host — addServer may have deduplicated to an existing entry.
                    let serverId = store.servers.first(where: { $0.host == server.host })?.id ?? server.id
                    store.selectServer(serverId)
                })
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Done") { showingTunnels = false }
                        }
                    }
            }
        }
    }

    // MARK: - Sections

    private func sessionSection(title: String, sessions: [SessionSummary]) -> some View {
        Section {
            sessionRows(sessions)
        } header: {
            Text(title).modifier(SessionSectionHeaderStyle())
        }
    }

    private func folderSection(group: SessionFolderGroup, sessions: [SessionSummary], hasMore: Bool) -> some View {
        Section {
            sessionRows(sessions, showFolder: false)

            if hasMore {
                NavigationLink(value: "folder:\(group.path)") {
                    Text("Show More")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        // Lines up with the titles above, past their dots.
                        .padding(.leading, SessionRow.titleInset)
                }
                .listRowInsets(SessionRow.listInsets)
            }
        } header: {
            HStack(spacing: 6) {
                Image(systemName: "folder")
                Text(group.displayName)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Button {
                    newSessionDirectory = group.path
                    showingNewSession = true
                } label: {
                    Image(systemName: "plus")
                        .frame(width: 44, height: 28, alignment: .trailing)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .disabled(store.connectionState != .connected)
                .accessibilityLabel("New session in \(group.displayName)")
            }
            .modifier(SessionSectionHeaderStyle())
        }
    }

    private func sessionRows(_ sessions: [SessionSummary], showFolder: Bool = true) -> some View {
        ForEach(sessions, id: \.resource) { summary in
            ForEach(nestedRows(summary)) { row in
                SessionListButton(
                    row: row,
                    showFolder: showFolder,
                    // Narrowed to one machine, naming it on every row is noise.
                    agentName: filter.machineID == nil
                        ? store.agentLabel(for: row.summary)
                        : store.agentName(for: row.summary.provider),
                    navigationPath: $navigationPath
                )
            }
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        if !searchText.isEmpty {
            // `archivedMatches` speaks for a search that found only those.
            if filter.archived || matchingSummaries(archived: true).isEmpty {
                ContentUnavailableView.search(text: searchText)
            }
        } else if filter.isActive && !store.sessionSummaries.isEmpty {
            VStack(spacing: 12) {
                Text(filter == SessionFilter(archived: true) ? "No archived sessions" : "No sessions match this filter")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Button("Show All") { clearFilter() }
                    .buttonStyle(.bordered)
            }
        } else {
            Text("Start a new session to chat with your agent")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
    }

    /// Leads on to archived sessions a search also found.
    @ViewBuilder
    private var archivedMatches: some View {
        let count = matchingSummaries(archived: true).count
        if count > 0 {
            Button {
                withAnimation(.snappy) { filter.archived = true }
            } label: {
                Label(count == 1 ? "1 archived match" : "\(count) archived matches", systemImage: "archivebox")
                    .font(.subheadline)
                    .foregroundStyle(Color.accentColor)
            }
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .listRowSeparator(.hidden)
        }
    }

    // MARK: - Filter

    private func clearFilter() {
        withAnimation(.snappy) { filter = SessionFilter() }
    }

    /// Which sessions the list shows and how it groups them. Machines appear
    /// when a gateway has several, agents when there is more than one.
    private var filterMenu: some View {
        let machines = store.machines
        let agents = filter.agents(from: store.agents, machines: machines)
        let summaries = store.sessionSummaries
        return Menu {
            Section("Show") {
                filterOption("Active", isSelected: !filter.archived) { filter.archived = false }
                filterOption("Archived", isSelected: filter.archived) { filter.archived = true }
            }

            if store.hasSeveralMachines {
                Section("Machine") {
                    filterOption("All Machines", isSelected: filter.machineID == nil) {
                        filter.select(machine: nil)
                    }
                    ForEach(machines) { machine in
                        filterOption(
                            machine.label,
                            detail: machineDetail(machine, in: summaries),
                            isSelected: filter.machineID == machine.id
                        ) {
                            filter.select(machine: machine)
                        }
                    }
                }
            }

            if agents.count > 1 || filter.provider != nil {
                Section("Agent") {
                    filterOption("All Agents", isSelected: filter.provider == nil) {
                        filter.provider = nil
                    }
                    ForEach(agents, id: \.provider) { agent in
                        filterOption(agent.displayName, isSelected: filter.provider == agent.provider) {
                            filter.provider = agent.provider
                        }
                    }
                }
            }

            // Not an inline Picker: in a menu that drops the section's title.
            Section("Group By") {
                ForEach(SessionGroupingMode.allCases, id: \.self) { mode in
                    filterOption(mode.title, isSelected: groupingMode == mode) {
                        groupingMode = mode
                    }
                }
            }
        } label: {
            Image(systemName: "line.3.horizontal.decrease")
                .foregroundStyle(filter.isActive ? Color.accentColor : Color.primary)
        }
        .accessibilityLabel("Filter")
        .accessibilityValue(filter.isActive ? "On" : "Off")
    }

    /// A menu row with a checkmark, and a second line when there is a detail.
    private func filterOption(
        _ title: String, detail: String? = nil, isSelected: Bool, select: @escaping () -> Void
    ) -> some View {
        Toggle(isOn: Binding(
            get: { isSelected },
            set: { _ in withAnimation(.snappy) { select() } }
        )) {
            Text(title)
            if let detail {
                Text(detail)
            }
        }
    }

    /// "Offline", or the agents a machine runs and how many sessions are working.
    private func machineDetail(_ machine: Machine, in summaries: [SessionSummary]) -> String {
        guard machine.connected else { return "Offline" }
        var parts = machine.agents.map { store.agentName(for: $0) }
        let working = summaries.filter { $0.status.isWorking && store.machine(of: $0)?.id == machine.id }.count
        if working > 0 { parts.append("\(working) working") }
        return parts.joined(separator: " · ")
    }

    /// What the list is narrowed to, each part removable with a tap, so a
    /// short list never looks like missing sessions.
    private var filterChips: some View {
        HStack(spacing: 8) {
            if filter.archived {
                filterChip("Archived") { filter.archived = false }
            }
            if let id = filter.machineID {
                filterChip(store.machines.first { $0.id == id }?.label ?? id) {
                    filter.select(machine: nil)
                }
            }
            if let provider = filter.provider {
                filterChip(store.agentName(for: provider)) { filter.provider = nil }
            }
        }
    }

    private func filterChip(_ title: String, remove: @escaping () -> Void) -> some View {
        Button {
            withAnimation(.snappy) { remove() }
        } label: {
            HStack(spacing: 5) {
                Text(title)
                    .lineLimit(1)
                Image(systemName: "xmark")
                    .font(.caption2.weight(.bold))
            }
            .font(.footnote.weight(.medium))
            .foregroundStyle(Color.accentColor)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Capsule().fill(Color.accentColor.opacity(0.12)))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Stop filtering by \(title)")
    }

    // MARK: - Server Switcher Menu

    private var serverSwitcherMenu: some View {
        Menu {
            if !store.servers.isEmpty {
                Section("Servers") {
                    ForEach(store.servers) { server in
                        Button {
                            store.selectServer(server.id)
                        } label: {
                            HStack {
                                Text(server.name)
                                if server.id == store.selectedServerId {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }
            }

            Section {
                Button {
                    showingAddServer = true
                } label: {
                    Label("Add Server", systemImage: "plus")
                }

                Button {
                    showingTunnels = true
                } label: {
                    Label("Dev Tunnels", systemImage: "network")
                }
            }
        } label: {
            HStack(spacing: 10) {
                Circle()
                    .fill(connectionDotColor)
                    .frame(width: 9, height: 9)
                Text(connectionLabel)
                    .font(.headline.weight(.semibold))
                    .lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
    }

    private var connectionDotColor: Color {
        store.connectionState == .connected ? .green : .orange
    }

    private var connectionLabel: String {
        if let server = store.selectedServer {
            return server.name
        }
        return "No Server"
    }

    // MARK: - Search placement

    private var searchPlacement: SearchFieldPlacement {
        if #available(iOS 26.0, *) {
            return .toolbar
        } else {
            return .navigationBarDrawer(displayMode: .automatic)
        }
    }

    // MARK: - Footer

    private var newSessionFooter: some View {
        HStack {
            Spacer()
            NewSessionButton()
        }
        .padding(.horizontal, 16)
        .padding(.bottom, 10)
        .padding(.top, 6)
    }
}

// MARK: - ConnectionStatusRow

/// Says why the list may be stale. Shown only while there is no connection;
/// the dot beside the server's name covers the rest.
struct ConnectionStatusRow: View {
    let state: AHPConnection.ConnectionState
    let stage: ConnectionStage
    let serverName: String?

    /// A connection that is down and between retries is still in progress.
    private var isInProgress: Bool { state != .disconnected || stage != .idle }

    var body: some View {
        HStack(spacing: 6) {
            if isInProgress {
                ProgressView()
                    .controlSize(.mini)
                ConnectionStageText(
                    stage: stage,
                    serverName: serverName,
                    fallback: state == .reconnecting ? "Reconnecting…" : "Connecting…"
                )
            } else {
                Image(systemName: "bolt.slash.fill")
                Text("Disconnected")
            }
        }
        .font(.caption.weight(.medium))
        .foregroundStyle(.orange)
    }
}

// MARK: - SessionRow

extension SessionStatus {
    /// A turn is running. `status` is a bit set - working is often combined
    /// with "read" (8 | 32) - so this tests the bit rather than comparing.
    var isWorking: Bool { contains(.inProgress) }
    /// Running, but stopped on the user (an approval, a question).
    var needsInput: Bool { contains(.inputNeeded) }
}

/// The dot at the start of a session row: grey at rest, pulsing green while
/// the agent works, orange while it waits on you.
struct SessionStatusDot: View {
    let status: SessionStatus
    @State private var pulse = false

    private var color: Color {
        if status.needsInput { return .orange }
        if status.isWorking { return healthyGreen }
        return Color(.systemGray4)
    }

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 8, height: 8)
            .background {
                if status.isWorking && !status.needsInput {
                    Circle()
                        .fill(color.opacity(0.35))
                        .frame(width: 8, height: 8)
                        .scaleEffect(pulse ? 2.4 : 1)
                        .opacity(pulse ? 0 : 1)
                        .animation(.easeOut(duration: 1.4).repeatForever(autoreverses: false), value: pulse)
                        .onAppear { pulse = true }
                        .onDisappear { pulse = false }
                }
            }
            .accessibilityLabel(status.needsInput ? "Waiting for you" : status.isWorking ? "Working" : "Idle")
    }
}

/// A session in a plain `List`: two lines, no card.
struct SessionRow: View {
    let summary: SessionSummary
    var showFolder: Bool = true
    /// The agent's display name; the raw provider id when not given.
    var agentName: String? = nil

    private static let dotSpacing: CGFloat = 10
    /// How far a title sits from the row's leading edge: the dot and its gap.
    static let titleInset: CGFloat = 8 + dotSpacing
    static let listInsets = EdgeInsets(top: 7, leading: 16, bottom: 7, trailing: 16)

    private var folderName: String? {
        guard showFolder, let wd = summary.workingDirectory, !wd.isEmpty else { return nil }
        return wd.split(separator: "/").last.map(String.init) ?? wd
    }

    var body: some View {
        HStack(spacing: Self.dotSpacing) {
            SessionStatusDot(status: summary.status)

            VStack(alignment: .leading, spacing: 1) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(summary.title.isEmpty ? "New Chat" : summary.title)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Spacer(minLength: 0)
                    Text(relativeTime(from: summary.modifiedAt))
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                        .fixedSize()
                }
                Text([folderName, agentName ?? summary.provider].compactMap(\.self).joined(separator: " · "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private func relativeTime(from timestamp: String) -> String {
        guard let date = AHPTimestamp.date(from: timestamp) else { return "" }
        let seconds = Int(Date().timeIntervalSince(date))
        if seconds < 60 { return "now" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes)m" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours)h" }
        let days = hours / 24
        if days < 7 { return "\(days)d" }
        let weeks = days / 7
        return "\(weeks)w"
    }
}

/// A date or folder heading in the session list.
struct SessionSectionHeaderStyle: ViewModifier {
    func body(content: Content) -> some View {
        content
            .font(.footnote.weight(.semibold))
            // The colour, not the `.secondary` style: a list header is already
            // dimmed, and the style would dim it twice.
            .foregroundStyle(Color.secondary)
            .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 4, trailing: 16))
    }
}

/// A `SessionRow` that opens its session, with Archive and Delete on a swipe,
/// and those and Rename on a long press.
struct SessionListButton: View {
    @Environment(AppStore.self) private var store
    let row: SessionTreeRow
    var showFolder: Bool = true
    let agentName: String
    @Binding var navigationPath: [String]

    @State private var renaming = false
    @State private var confirmingArchive = false

    private var uri: String { row.summary.resource }
    private var isArchived: Bool { row.summary.status.contains(.isArchived) }

    var body: some View {
        Button {
            Task {
                await store.selectSession(uri: uri)
                navigationPath = [uri]
            }
        } label: {
            SessionRow(summary: row.summary, showFolder: showFolder, agentName: agentName)
                .padding(.leading, row.inset)
        }
        .buttonStyle(.plain)
        .listRowInsets(SessionRow.listInsets)
        // Separators start at the title, like Mail's, not under the dot.
        .alignmentGuide(.listRowSeparatorLeading) { _ in row.inset + SessionRow.titleInset }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            deleteButton
            archiveButton.tint(.indigo)
        }
        .contextMenu {
            Button("Rename…", systemImage: "pencil") { renaming = true }
                .disabled(store.connectionState != .connected)
            archiveButton
            deleteButton
        }
        .renameSession(row.summary, isPresented: $renaming)
        .confirmArchiving(isPresented: $confirmingArchive) { archive(true) }
    }

    private var archiveButton: some View {
        Button(isArchived ? "Unarchive" : "Archive",
               systemImage: isArchived ? "tray.and.arrow.up" : "archivebox") {
            if !isArchived, row.summary.status.isWorking {
                confirmingArchive = true
            } else {
                archive(!isArchived)
            }
        }
        .disabled(store.connectionState != .connected)
    }

    private func archive(_ archived: Bool) {
        Task { await store.setArchived(archived, uri: uri) }
    }

    private var deleteButton: some View {
        Button("Delete", systemImage: "trash", role: .destructive) {
            Task { await store.disposeSession(uri: uri) }
        }
    }
}

// MARK: - NewSessionButton

struct NewSessionButton: View {
    @Environment(AppStore.self) private var store
    @Environment(\.colorScheme) private var colorScheme
    @State private var showingPicker = false

    private var buttonTint: Color {
        colorScheme == .dark
            ? Color(red: 0.12, green: 0.13, blue: 0.18)
            : .black
    }

    var body: some View {
        Button {
            showingPicker = true
        } label: {
            Image(systemName: "plus")
                .font(.body.weight(.semibold))
                .foregroundStyle(.white)
                .frame(width: 50, height: 50)
        }
        .buttonStyle(.plain)
        .background(
            Capsule(style: .continuous)
                .fill(buttonTint)
        )
        .clipShape(Capsule(style: .continuous))
        .disabled(store.connectionState != .connected)
        .opacity(store.connectionState != .connected ? 0.7 : 1)
        .sheet(isPresented: $showingPicker) {
            NavigationStack {
                AgentPicker { provider, model, workingDirectory, config in
                    showingPicker = false
                    Task {
                        await store.createSession(
                            provider: provider,
                            model: model,
                            workingDirectory: workingDirectory,
                            config: config
                        )
                    }
                }
                .navigationTitle("New Chat")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { showingPicker = false }
                    }
                }
            }
            // Full height: the host's settings sit below the fold of a half sheet.
            .presentationDetents([.large])
        }
    }
}

// MARK: - ConnectionIndicator

struct ConnectionIndicator: View {
    @Environment(AppStore.self) private var store

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 8, height: 8)
            .help(label)
    }

    private var color: Color {
        switch store.connectionState {
        case .connected: .green
        case .connecting, .reconnecting: .orange
        case .disconnected: .red
        }
    }

    private var label: String {
        switch store.connectionState {
        case .connected: "Connected"
        case .connecting: "Connecting…"
        case .reconnecting: "Reconnecting…"
        case .disconnected: "Disconnected"
        }
    }
}

extension SessionSummary {
    /// The folder the sidebar files this session under.
    ///
    /// Since 0.9.0 a session can span several working directories
    /// (`workingDirectories`); the first is the one it was created in.
    var workingDirectory: String? {
        workingDirectories?.first
    }
}
