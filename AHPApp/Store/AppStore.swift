import AgentHostProtocol
import AgentHostProtocolClient
import DevTunnelsClient
import Foundation
import Observation
import SwiftUI

// MARK: - AppStore

struct SessionDebugEvent {
    var label: String
    var detail: String?
    var timestamp: Date
}

struct SessionDebugStatus {
    var lastTrigger: String?
    var lastTriggerDetail: String?
    var lastTriggerAt: Date?
    var lastConnectionStateChangeAt: Date?
    var lastSuccessfulConnectAt: Date?
    var lastSuccessfulReconnectAt: Date?
    var lastSessionSummariesFetchAt: Date?
    var lastSessionRefreshAt: Date?
    var lastSessionRefreshURI: String?
    var lastAutoAuthError: String?
    var recentEvents: [SessionDebugEvent] = []
}

/// How far a connect or reconnect has got, so the UI can say what it is
/// waiting on rather than showing one "Reconnecting…" that looks frozen.
enum ConnectionStage: Equatable {
    /// Nothing in flight.
    case idle
    /// Asking a connection that may have died while the app was away
    /// whether it still answers.
    case checking
    /// Opening the socket (and, for a tunnel, fetching its endpoint first).
    case opening(attempt: Int, of: Int)
    /// The socket is open; the server has yet to answer the handshake.
    case waitingForServer(since: Date)
    /// Connected; fetching the session list.
    case loadingSessions
    /// An attempt failed; the next one starts at `at`.
    case retrying(attempt: Int, of: Int, at: Date)
}

/// Central state container for the AHP client app.
///
/// Holds the root state (agents/models), per-session state, and the active connection.
/// All state mutations flow through the protocol's pure reducers, ensuring consistency
/// with the server.
@Observable
@MainActor
final class AppStore {

    // MARK: - Published State

    /// Root state: available agents and active session count.
    var rootState = RootState(agents: [])

    /// Per-session state keyed by session URI. Populated lazily — only sessions
    /// the user has actually opened (or just created) have full state here.
    var sessions: [String: SessionState] = [:]

    /// Per-chat state keyed by chat URI.
    ///
    /// Since multi-chat (spec 0.9.0) a session no longer carries its
    /// conversation: turns, the active turn, queued messages and input requests
    /// live on a separate chat channel, named by `SessionState.defaultChat`.
    /// Every subscribed session gets its default chat subscribed alongside it;
    /// see ``syncChatSubscription(forSession:)``.
    var chats: [String: ChatState] = [:]

    /// Session URI → the chat URI subscribed on its behalf.
    private var sessionChatURIs: [String: String] = [:]

    /// Session URI → a chat other than the default that the user opened: a
    /// side chat, or a subagent's worker chat. Absent means the default chat.
    private var selectedChatURIs: [String: String] = [:]

    /// Chat URIs with a `subscribe` in flight, to avoid duplicate subscribes.
    private var subscribingChats: Set<String> = []

    /// Chats still shown from a previous connection but not subscribed on
    /// this one. A full connect starts over with only the root channel, so
    /// until each is subscribed again nothing new arrives on it.
    private var staleChatURIs: Set<String> = []

    /// Lightweight summary cache for every session the server knows about,
    /// keyed by session URI. Populated on connect via `listSessions`, and kept
    /// fresh by `root/sessionAdded`, `root/sessionRemoved`, and
    /// `root/sessionSummaryChanged`. The sidebar renders from this cache so
    /// hundreds of sessions don't require hundreds of `subscribe` round-trips.
    var sessionSummariesCache: [String: SessionSummary] = [:]

    /// Per-session model selection chosen in the UI. The protocol no longer
    /// tracks a session-level model — model is selected per `Message` — so the
    /// app keeps the user's choice locally and stamps it onto outgoing messages.
    var selectedModelIds: [String: String] = [:]

    /// Per-terminal state keyed by terminal URI. Populated lazily when a tool
    /// result references a terminal resource.
    var terminals: [String: TerminalState] = [:]

    /// Changesets being looked at, by channel URI (see ``openChangeset(uri:)``).
    var changesets: [String: ChangesetState] = [:]

    /// What the host offers for automations (`InitializeResult.automations`);
    /// `nil` when it has none, which hides the Automations screen.
    var automationCapabilities: AutomationCapabilities?
    /// What to type to be offered suggestions; empty when the host has none.
    ///
    /// A gateway advertises only what all its hosts agree on, so "nothing
    /// advertised" can still mean that this chat's host has them. Then the
    /// usual two are tried, until a host says it lacks the command.
    private(set) var completionTriggers = AppStore.usualCompletionTriggers
    static let usualCompletionTriggers = ["/", "@"]

    /// Whether the host's handshake offered account quota (the ahp-py
    /// extension; see `AccountQuota.swift`).
    var declaresAccountQuota = false

    /// One-off model answers (`ext-model-responses`) by channel, while shown.
    var modelResponses: [String: ModelResponse] = [:]

    /// The automation catalogue, once the Automations screen subscribed to it.
    var automations: AutomationState?

    /// What this connection may do with sharing, per session URI (the
    /// ahp-py extension; see `SessionSharing.swift`). Absent until asked.
    var sessionSharing: [String: SessionSharing] = [:]

    /// Terminal URIs we have in-flight subscriptions for, to avoid duplicate subscribes.
    private var subscribingTerminals: Set<String> = []
    /// Changeset URIs a view has open, whether or not their state has arrived.
    private var openChangesets: Set<String> = []

    /// Currently selected session URI.
    var selectedSessionURI: String?

    /// A session the app has been asked to open, such as a delegated session
    /// followed from its parent's tool call. `ContentView` observes it, selects
    /// the session (switching server if needed) and clears it.
    var requestedSessionURI: String?

    /// Session URIs whose cached full state must be revalidated with a fresh
    /// `subscribe` before we can trust them after a full reconnect/connect.
    private var staleSessionURIs: Set<String> = []

    /// Session URIs currently being refreshed from the server.
    private var syncingSessionURIs: Set<String> = []

    /// Sessions the user explicitly opened or created. These should remain
    /// available even if they no longer match the background prefetch heuristic.
    private var retainedSessionURIs: Set<String> = []

    /// Sessions subscribed in the background because they are currently active.
    private var autoPrefetchedSessionURIs: Set<String> = []
    /// Changes sent to sessions that are followed only to hear the answer,
    /// by session, still unanswered. See ``changeSession(uri:_:)``.
    private var answersAwaited: [String: Int] = [:]
    var answersAwaitedForTesting: Int { answersAwaited.count }
    var clientIdForTesting: String { connection.clientId }

    /// Sessions (or root) whose agent rejected our last request with
    /// `AuthRequired` (-32007). Surfaced inline in the chat view rather than as
    /// a global error modal, so the user can sign in to the agent without
    /// losing context. The empty string `""` represents a connection-level
    /// auth requirement (e.g. from `notify/authRequired` with no session).
    var sessionsRequiringAuth: Set<String> = []

    /// Protected resources advertised by the server alongside the last
    /// `AuthRequired` error, keyed by session URI (or `""` for connection-level).
    /// Drives the inline sign-in panel; empty array means the server didn't
    /// include a structured payload and we can only offer a retry.
    var authRequiredResources: [String: [ProtectedResourceMetadata]] = [:]

    /// In-flight authenticate attempt per session, used to disable the panel
    /// while we push the token.
    var authenticatingSessions: Set<String> = []

    /// Connection status.
    var connectionState: AHPConnection.ConnectionState = .disconnected

    /// `true` while a reconnect (or fallback connect) is in progress.
    var isReconnecting = false

    /// Debounced banner state for the chat view: `true` once a connect or
    /// reconnect has been in flight longer than a moment.
    var isReconnectBannerVisible = false

    /// Where the connect or reconnect in flight has got to.
    private(set) var connectionStage: ConnectionStage = .idle

    /// Default working directory reported by the server (from `InitializeResult.defaultDirectory`).
    var defaultDirectory: String?

    /// Last error message for display.
    var errorMessage: String?

    /// Saved server configurations.
    var servers: [ServerConfiguration] = []

    /// Currently selected server ID.
    var selectedServerId: UUID? {
        didSet {
            if let id = selectedServerId {
                UserDefaults.standard.set(id.uuidString, forKey: "selectedServerId")
            } else {
                UserDefaults.standard.removeObject(forKey: "selectedServerId")
            }
        }
    }

    /// The currently selected server configuration.
    var selectedServer: ServerConfiguration? {
        guard let id = selectedServerId else { return nil }
        return servers.first { $0.id == id }
    }

    /// Bumped on every pin change; UserDefaults itself is not observed.
    private var pinnedFoldersVersion = 0

    /// Debug-only connection/session troubleshooting data.
    var sessionDebugStatus = SessionDebugStatus()

    // MARK: - Computed Properties

    /// The currently selected session state, if any.
    var currentSession: SessionState? {
        guard let uri = selectedSessionURI else { return nil }
        return sessions[uri]
    }

    /// The chat the selected session's conversation lives on.
    var currentChatURI: String? {
        guard let uri = selectedSessionURI else { return nil }
        return sessionChatURIs[uri]
    }

    /// The selected session's conversation: turns, the active turn, queued and
    /// steering messages.
    var currentChat: ChatState? {
        guard let uri = currentChatURI else { return nil }
        return chats[uri]
    }

    /// The selected session's chats a user can open, in the host's order:
    /// every chat except hidden ones and archived ones, though the chat open
    /// now is always listed.
    var currentSessionChats: [ChatSummary] {
        guard let session = currentSession else { return [] }
        let open = currentChatURI
        return session.chats.filter { chat in
            if chat.resource == open { return true }
            if chat.interactivity == .hidden { return false }
            return !chat.status.contains(.isArchived)
        }
    }

    /// The selected session's default chat, where its main conversation is.
    var currentDefaultChatURI: String? {
        guard let uri = selectedSessionURI, let session = sessions[uri] else { return nil }
        return session.defaultChat ?? session.chats.first?.resource
    }

    /// True when the open chat is one the user can watch but not write to,
    /// such as a subagent's worker chat: its turns are another agent's prompts.
    var isCurrentChatReadOnly: Bool {
        guard let uri = currentChatURI else { return false }
        let interactivity = chats[uri]?.interactivity
            ?? currentSession?.chats.first(where: { $0.resource == uri })?.interactivity
        return interactivity == .readOnly || interactivity == .hidden
    }

    /// True when the open chat is an interactive worker chat: a tool opened
    /// it, and the host takes only steering messages into it, and only while
    /// its turn runs (no new turns, no queued messages).
    var isCurrentChatSteerOnly: Bool {
        guard let uri = currentChatURI else { return false }
        let origin = chats[uri]?.origin
            ?? currentSession?.chats.first(where: { $0.resource == uri })?.origin
        return Self.isSteerOnly(origin: origin, readOnly: isCurrentChatReadOnly)
    }

    static func isSteerOnly(origin: ChatOrigin?, readOnly: Bool) -> Bool {
        guard !readOnly, case .tool = origin else { return false }
        return true
    }

    /// Questions the agent is waiting on in the current chat, oldest first.
    ///
    /// Since 0.9.0 an input request is not a list on the session but a
    /// response part of the active turn; it is pending until the part carries
    /// a `response`.
    var currentInputRequests: [ChatInputRequest] {
        (currentChat?.activeTurn?.responseParts ?? []).compactMap { part in
            guard case .inputRequest(let input) = part, input.response == nil else { return nil }
            return input.request
        }
    }

    var isCurrentSessionStale: Bool {
        guard let uri = selectedSessionURI else { return false }
        return staleSessionURIs.contains(uri)
    }

    var isCurrentSessionSyncing: Bool {
        guard let uri = selectedSessionURI else { return false }
        return syncingSessionURIs.contains(uri)
    }

    /// All session summaries, sorted by most recent.
    ///
    /// Merges the lightweight `sessionSummariesCache` (every session the server
    /// knows about) with the live `summary` field of any sessions we have
    /// subscribed to — the live one wins, so optimistic in-flight updates are
    /// reflected immediately for the open chat.
    var sessionSummaries: [SessionSummary] {
        var merged = sessionSummariesCache
        for (uri, state) in sessions {
            // `SessionState` no longer embeds a `SessionSummary`; overlay its
            // live, inlined metadata fields onto the cached catalog summary
            // (which still owns the identity fields: resource/createdAt/modifiedAt).
            guard var summary = merged[uri] else { continue }
            summary.provider = state.provider
            summary.title = state.title
            // Not `state.status`: hosts aggregate a session's status across
            // its chats into the catalog summary (ahp-host does), and
            // the session channel's own field can stay Idle while a chat works.
            // Overlaying it greyed out the working dot on every open session.
            summary.activity = state.activity
            summary.project = state.project
            summary.workingDirectories = state.workingDirectories
            summary.annotations = state.annotations
            merged[uri] = summary
        }
        return merged.values.sorted { $0.modifiedAt > $1.modifiedAt }
    }

    /// Sessions that `parentURI` delegated work to, newest first.
    func delegatedSessions(of parentURI: String) -> [SessionSummary] {
        Self.delegatedSessions(of: parentURI, in: sessionSummaries)
    }

    /// The sessions started by one tool call of one chat, newest first.
    func delegatedSessions(forToolCall id: String, inChat chat: String) -> [SessionSummary] {
        Self.delegatedSessions(forToolCall: id, inChat: chat, in: sessionSummaries)
    }

    static func delegatedSessions(
        of parentURI: String, in summaries: [SessionSummary]
    ) -> [SessionSummary] {
        summaries.filter { DelegationOrigin($0.origin)?.session == parentURI }
            .sorted { $0.modifiedAt > $1.modifiedAt }
    }

    static func delegatedSessions(
        forToolCall id: String, inChat chat: String, in summaries: [SessionSummary]
    ) -> [SessionSummary] {
        summaries.filter {
            guard let origin = DelegationOrigin($0.origin) else { return false }
            return origin.toolCallID == id && origin.chat == chat
        }
        .sorted { $0.modifiedAt > $1.modifiedAt }
    }

    /// Those of `summaries` to list at the top level: a delegated session whose
    /// parent is listed is shown under that parent instead. Orphans stay.
    static func topLevel(_ summaries: [SessionSummary]) -> [SessionSummary] {
        let listed = Set(summaries.map(\.resource))
        return summaries.filter { summary in
            guard let parent = DelegationOrigin(summary.origin)?.session else { return true }
            return !listed.contains(parent)
        }
    }

    /// The sessions of `summaries` that are filed away, or those that are not.
    /// A delegated session goes where its parent is, so archiving a session
    /// never moves its helpers to the top of the list.
    static func sessions(_ summaries: [SessionSummary], archived: Bool) -> [SessionSummary] {
        let byURI = Dictionary(summaries.map { ($0.resource, $0) }, uniquingKeysWith: { first, _ in first })
        return summaries.filter { summary in
            var seen: Set<String> = []
            var next: SessionSummary? = summary
            while let current = next, seen.insert(current.resource).inserted {
                if current.status.contains(.isArchived) { return archived }
                next = DelegationOrigin(current.origin).flatMap { byURI[$0.session] }
            }
            return !archived
        }
    }

    /// The session to show once the selected one is gone: the latest active one.
    private var nextSessionURI: String? {
        Self.sessions(sessionSummaries, archived: false).first?.resource
    }

    /// Whether `uri` itself is filed away.
    func isArchived(_ uri: String) -> Bool {
        sessionSummariesCache[uri]?.status.contains(.isArchived) == true
    }

    /// Available agents from root state.
    var agents: [AgentInfo] {
        rootState.agents
    }

    /// What to call `provider` on screen: its `displayName`, not its id. Behind
    /// a gateway the ids are machine-scoped (`claude-my-mac-mini`) and the
    /// display names are what tell them apart ("Claude (Mac mini)").
    func agentName(for provider: String) -> String {
        agents.first(where: { $0.provider == provider })?.displayName ?? provider
    }

    /// Folders `provider`'s sessions worked in, most recent first.
    ///
    /// A gateway in front of several machines advertises no default directory —
    /// no one folder is right for all of them — so these are the best starting
    /// points the app has. They are already machine-qualified URIs
    /// (`file://<node>/…`), which is what browsing through a gateway needs.
    /// Every agent's when `provider` is nil.
    func recentFolders(for provider: String?, limit: Int = 8) -> [String] {
        var seen = Set<String>()
        return sessionSummaries
            .filter { provider == nil || $0.provider == provider }
            .compactMap { $0.workingDirectories?.first }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
            .prefix(limit)
            .map { $0 }
    }

    /// True when this server is an ahp-gateway using its `ahp-file:`
    /// scheme, judged by its sessions' folders; its root lists the machines.
    var speaksGatewayFolders: Bool {
        sessionSummaries.contains { summary in
            summary.workingDirectories?.contains { $0.hasPrefix("\(FolderURI.gatewayScheme):") } == true
        }
    }

    /// What is in `uri` on the host: folders first, then files, each by name.
    func listFolder(_ uri: String) async throws -> [FolderEntry] {
        try await connection.resourceList(uri: uri)
            .map { FolderEntry(name: $0.name, isDirectory: $0.type == "directory") }
            .sorted { lhs, rhs in
                if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
    }

    /// A file on the host, decoded from whichever encoding it came back in.
    func readFile(_ uri: String) async throws -> HostFile {
        let result = try await connection.resourceRead(uri: uri)
        let data: Data
        switch result.encoding {
        case .utf8: data = Data(result.data.utf8)
        case .base64: data = Data(base64Encoded: result.data, options: .ignoreUnknownCharacters) ?? Data()
        }
        return HostFile(uri: uri, data: data, contentType: result.contentType)
    }

    /// Fetch and install the fonts `meta` declares, in place of any sync still
    /// running. In the background: a slow font must not hold up the sessions,
    /// and text on screen redraws when one arrives.
    private func startFontSync(_ meta: [String: AnyCodable]?) {
        fontSyncTask?.cancel()
        fontSyncTask = Task { [weak self] in await self?.syncDeclaredFonts(meta) }
    }

    /// Sync fonts after a reconnect, if it said anything about them. A gateway
    /// lists its machines' fonts in the root snapshot, which is how one that was
    /// offline at connect time brings its own; a host that refused the
    /// `reconnect` was initialized afresh. A replay, or a bare host's root,
    /// says nothing, and leaves the installed fonts alone.
    private func syncFonts(afterReconnect result: ReconnectResult) async {
        var sources = [await connection.handshakeMeta]
        if case .snapshot(let snapshots) = result {
            for case .root(let root) in snapshots.snapshots.map(\.state) {
                sources.append(root.meta)
            }
        }
        if let meta = sources.compactMap({ $0 }).first(where: { $0[FontDeclarationParser.metaKey] != nil }) {
            startFontSync(meta)
        }
    }

    /// Hand the host's font declaration to `FontAssets`.
    private func syncDeclaredFonts(_ meta: [String: AnyCodable]?) async {
        let declarations = FontDeclarationParser.parse(metaValue: meta?[FontDeclarationParser.metaKey]?.value)
        guard !declarations.isEmpty else {
            fonts.clear()
            return
        }
        print("[AHP] host declares \(declarations.count) font(s): \(declarations.map(\.family).joined(separator: ", "))")
        await fonts.sync(declarations) { uri in
            try await self.readFile(uri)
        }
    }

    /// The working folder of the open session, for browsing and resolving
    /// relative links in its replies.
    var currentWorkingDirectory: String? {
        currentSession?.workingDirectories?.first
    }

    // MARK: - Pinned folders

    /// Folders the user pinned on the selected server, in pin order. Stored
    /// per server: a folder URI only means something to the host it came from.
    var pinnedFolders: [String] {
        guard let key = pinnedFoldersKey else { return [] }
        _ = pinnedFoldersVersion  // observed, so pinning redraws
        return UserDefaults.standard.stringArray(forKey: key) ?? []
    }

    func isPinned(_ uri: String) -> Bool {
        pinnedFolders.contains(uri)
    }

    func togglePin(_ uri: String) {
        guard let key = pinnedFoldersKey else { return }
        var pins = pinnedFolders
        if let index = pins.firstIndex(of: uri) {
            pins.remove(at: index)
        } else {
            pins.append(uri)
        }
        UserDefaults.standard.set(pins, forKey: key)
        pinnedFoldersVersion += 1
    }

    private var pinnedFoldersKey: String? {
        selectedServerId.map { "pinnedFolders.\($0.uuidString)" }
    }

    /// All models across all agents.
    var allModels: [SessionModelInfo] {
        agents.flatMap(\.models)
    }

    // MARK: - Private

    let connection: AHPConnection
    private let currentDateProvider: () -> Date
    private let reconnectBannerDelayNanoseconds: UInt64
    private var connectionSetupTask: Task<Void, Never>?
    private let serverStorage = ServerStorage.shared
    private var sessionReducer_ = AHPSessionReducer()
    private var activeConnectTask: Task<Void, Never>?
    private var activeReconnectTask: Task<Void, Never>?
    /// Readable so tests can wait for it.
    private(set) var fontSyncTask: Task<Void, Never>?
    private let fonts: FontAssets
    private var reconnectBannerTask: Task<Void, Never>?
    private let foregroundPingTimeout: Duration
    private let activeSessionPrefetchLimit = 5

    // MARK: - Init

    init(
        connection: AHPConnection = AHPConnection(),
        currentDateProvider: @escaping () -> Date = Date.init,
        reconnectBannerDelayNanoseconds: UInt64 = 700_000_000,
        foregroundPingTimeout: Duration = .seconds(3),
        fonts: FontAssets? = nil
    ) {
        self.fonts = fonts ?? .shared
        let conn = connection
        self.connection = conn
        self.currentDateProvider = currentDateProvider
        self.reconnectBannerDelayNanoseconds = reconnectBannerDelayNanoseconds
        self.foregroundPingTimeout = foregroundPingTimeout

        // Load saved servers
        servers = serverStorage.fetchServers()

        // Restore last selected server
        if let savedId = UserDefaults.standard.string(forKey: "selectedServerId"),
           let uuid = UUID(uuidString: savedId),
           servers.contains(where: { $0.id == uuid }) {
            selectedServerId = uuid
        }

        #if DEBUG && targetEnvironment(simulator)
        applyDebugLaunchServer()
        #endif

        connectionSetupTask = Task { [weak self] in
            await conn.setOnAction { [weak self] envelope in
                self?.handleAction(envelope)
            }
            await conn.setOnNotification { [weak self] notification in
                self?.handleNotification(notification)
            }
            await conn.setOnStateChange { [weak self] state in
                self?.connectionState = state
                self?.recordConnectionStateChange()
            }
            await conn.setOnUnexpectedDisconnect { [weak self] in
                guard let self else { return }
                Task { await self.reconnect(debugTrigger: "unexpected disconnect") }
            }
            await conn.setOnTransportOpened { [weak self] in
                guard let self, case .opening = self.connectionStage else { return }
                self.setConnectionStage(.waitingForServer(since: self.now()))
            }
        }

    }

    private func now() -> Date {
        currentDateProvider()
    }

    private func connectionStatusLabel(_ state: AHPConnection.ConnectionState) -> String {
        switch state {
        case .connected: "connected"
        case .connecting: "connecting"
        case .reconnecting: "reconnecting"
        case .disconnected: "disconnected"
        }
    }

    private func recordConnectionTrigger(_ trigger: String, detail: String? = nil) {
        appendDebugEvent(label: trigger, detail: detail)
        sessionDebugStatus.lastTrigger = trigger
        sessionDebugStatus.lastTriggerDetail = detail
        sessionDebugStatus.lastTriggerAt = now()
    }

    private func appendDebugEvent(label: String, detail: String? = nil) {
        let event = SessionDebugEvent(label: label, detail: detail, timestamp: now())
        if let last = sessionDebugStatus.recentEvents.last,
           last.label == event.label,
           last.detail == event.detail {
            sessionDebugStatus.recentEvents[sessionDebugStatus.recentEvents.count - 1] = event
        } else {
            sessionDebugStatus.recentEvents.append(event)
            if sessionDebugStatus.recentEvents.count > 6 {
                sessionDebugStatus.recentEvents.removeFirst(sessionDebugStatus.recentEvents.count - 6)
            }
        }
    }

    private func recordConnectionStateChange() {
        sessionDebugStatus.lastConnectionStateChangeAt = now()
    }

    private func recordSuccessfulConnect() {
        sessionDebugStatus.lastSuccessfulConnectAt = now()
    }

    private func recordSuccessfulReconnect() {
        sessionDebugStatus.lastSuccessfulReconnectAt = now()
    }

    private func setReconnectInFlight(_ active: Bool) {
        isReconnecting = active
    }

    /// Move to `stage`. The banner follows it, shown only once something has
    /// been in flight for longer than the debounce, so a quick check or
    /// reconnect never flashes it.
    private func setConnectionStage(_ stage: ConnectionStage) {
        let wasIdle = connectionStage == .idle
        connectionStage = stage

        guard stage != .idle else {
            reconnectBannerTask?.cancel()
            reconnectBannerTask = nil
            isReconnectBannerVisible = false
            return
        }
        guard wasIdle else { return }

        let delay = reconnectBannerDelayNanoseconds
        reconnectBannerTask = Task { @MainActor [weak self] in
            guard let self else { return }
            if delay > 0 {
                try? await Task.sleep(nanoseconds: delay)
            }
            guard !Task.isCancelled, self.connectionStage != .idle else { return }
            self.isReconnectBannerVisible = true
        }
    }

    private func updateStoredServer(_ server: ServerConfiguration) {
        guard let index = servers.firstIndex(where: { $0.id == server.id }) else { return }
        servers[index] = server
        serverStorage.saveServer(server)
    }

    private func clearTunnelAuthentication(for server: ServerConfiguration) {
        TunnelTokenStore.delete()
        var cleared = server
        cleared.token = ""
        cleared.connectAccessToken = nil
        updateStoredServer(cleared)
    }

    private func prepareTunnelServerForConnection(_ server: ServerConfiguration) async -> ServerConfiguration? {
        guard server.isTunnel,
              let tunnelId = server.tunnelId,
              let clusterId = server.clusterId else {
            return server
        }

        guard let cachedToken = TunnelTokenStore.load(), !cachedToken.isEmpty else {
            clearTunnelAuthentication(for: server)
            errorMessage = tunnelAuthenticationExpiredMessage
            return nil
        }

        var updatedServer = server
        if updatedServer.token != cachedToken {
            updatedServer.token = cachedToken
            updateStoredServer(updatedServer)
        }

        do {
            let client = TunnelManagementClient(accessToken: cachedToken)
            let tunnel = try await client.getTunnel(
                clusterId: clusterId,
                tunnelId: tunnelId,
                options: TunnelRequestOptions(
                    includePorts: true,
                    tokenScopes: [TunnelAccessScopes.connect]
                )
            )
            guard let connectToken = TunnelConnection.connectToken(from: tunnel),
                  !connectToken.isEmpty else {
                errorMessage = tunnelConnectTokenUnavailableMessage
                return nil
            }
            guard DevTunnelServerEndpoint.updateEndpoint(for: &updatedServer, from: tunnel) else {
                errorMessage = tunnelEndpointUnavailableMessage
                return nil
            }

            updatedServer.connectAccessToken = connectToken
            if let index = servers.firstIndex(where: { $0.id == updatedServer.id }) {
                servers[index].token = updatedServer.token
                servers[index].scheme = updatedServer.scheme
                servers[index].host = updatedServer.host
                servers[index].connectAccessToken = connectToken
                serverStorage.saveServer(servers[index])
            }
            return updatedServer
        } catch {
            if isTunnelAuthenticationFailure(error) {
                clearTunnelAuthentication(for: updatedServer)
                errorMessage = tunnelAuthenticationExpiredMessage
                return nil
            }

            if let connectToken = updatedServer.connectAccessToken, !connectToken.isEmpty {
                return updatedServer
            }

            errorMessage = "Couldn't refresh the Dev Tunnel access token: \(error.localizedDescription)"
            return nil
        }
    }

    func handleSceneActive() async {
        recordConnectionTrigger("scene active")

        guard selectedServer != nil else {
            recordConnectionTrigger("scene active", detail: "ignored: no server")
            return
        }

        if let activeConnectTask {
            recordConnectionTrigger("scene active", detail: "waiting for active connect")
            await activeConnectTask.value
            return
        }

        if let activeReconnectTask {
            recordConnectionTrigger("scene active", detail: "waiting for active reconnect")
            await activeReconnectTask.value
            return
        }

        switch connectionState {
        case .connected:
            // Coming back from the background, a connection that looks
            // connected may be dead, or may be fine. Throwing a live one away
            // costs a whole handshake, which through a gateway waits on every
            // machine behind it, so ask it first.
            setConnectionStage(.checking)
            let alive = await connection.respondsToPing(within: foregroundPingTimeout)
            setConnectionStage(.idle)
            if alive {
                recordConnectionTrigger("scene active", detail: "connection alive")
                return
            }
            let canReconnect = await connection.canReconnect
            if canReconnect {
                await reconnect(debugTrigger: "scene active reconnect")
            } else {
                await connect(debugTrigger: "scene active connect")
            }
        case .disconnected:
            let canReconnect = await connection.canReconnect
            if canReconnect {
                await reconnect(debugTrigger: "scene active reconnect")
            } else {
                await connect(debugTrigger: "scene active connect")
            }
        case .connecting, .reconnecting:
            recordConnectionTrigger("scene active", detail: "ignored: state \(connectionStatusLabel(connectionState))")
        }
    }

    // MARK: - Server Management

    /// Add a new server configuration and persist it.
    /// For tunnel servers, if a server with the same tunnel identity already exists, updates it instead.
    func addServer(_ server: ServerConfiguration) {
        if server.isTunnel,
           let existingIndex = servers.firstIndex(where: {
               $0.tunnelId == server.tunnelId && $0.clusterId == server.clusterId
           }) {
            var updated = server
            updated = ServerConfiguration(
                id: servers[existingIndex].id,
                name: server.name,
                scheme: server.scheme,
                host: server.host,
                token: server.token,
                tunnelId: server.tunnelId,
                clusterId: server.clusterId,
                connectAccessToken: server.connectAccessToken
            )
            servers[existingIndex] = updated
            serverStorage.saveServer(updated)
            return
        }
        servers.append(server)
        serverStorage.saveServer(server)
    }

    /// Update an existing server configuration and persist it.
    func updateServer(_ server: ServerConfiguration) {
        if let index = servers.firstIndex(where: { $0.id == server.id }) {
            let needsReconnect = selectedServerId == server.id &&
                (servers[index].scheme != server.scheme ||
                 servers[index].host != server.host ||
                 servers[index].token != server.token)

            servers[index] = server
            serverStorage.saveServer(server)

            if needsReconnect {
                Task {
                    await disconnect()
                    await connect()
                }
            }
        }
    }

    /// Delete a server configuration.
    func deleteServer(id: UUID) {
        servers.removeAll { $0.id == id }
        serverStorage.deleteServer(id: id)
        if selectedServerId == id {
            selectedServerId = nil
            Task { await disconnect() }
        }
    }

    /// Select a server and (re)connect to it.
    ///
    /// Always handles connection lifecycle internally — callers MUST NOT call
    /// `connect()` afterwards. If the same server is already selected and
    /// connected, this is a no-op. If a different server is currently active
    /// it is disconnected first so per-server state (sessions, subscriptions,
    /// the live WebSocket) can't leak between servers.
    func selectServer(_ id: UUID) {
        guard servers.contains(where: { $0.id == id }) else { return }
        if selectedServerId == id && connectionState == .connected { return }
        let needsDisconnect = selectedServerId != nil && connectionState != .disconnected
        Task {
            if needsDisconnect {
                await disconnect()
            }
            selectedServerId = id
            await connect()
        }
    }

    // MARK: - Connection

    /// Errors from server validation.
    enum ValidationError: LocalizedError {
        case invalidURL
        case localNetworkPermissionNeeded
        case connectionFailed(String)

        var errorDescription: String? {
            switch self {
            case .invalidURL: "Invalid server URL"
            case .localNetworkPermissionNeeded: "Local network access required"
            case .connectionFailed(let msg): msg
            }
        }
    }

    /// Validate a server configuration by attempting a test connection.
    /// Returns successfully if the connection + initialize handshake succeeds.
    /// Throws `ValidationError.localNetworkPermissionNeeded` if iOS permission is required.
    func validateServer(_ server: ServerConfiguration) async throws {
        guard let url = URL(string: server.endpointURLString) else {
            throw ValidationError.invalidURL
        }

        // Use a temporary connection so we don't clobber the main one.
        let testConnection = AHPConnection()
        do {
            try await testConnection.connect(to: url)
            await testConnection.disconnect()
        } catch {
            // When local network access is denied, iOS returns URL errors in
            // the -1001…-1200 range. Rather than guessing whether the host is
            // local, let the OS tell us: if we get a network-layer error, try
            // the Bonjour permission check and surface the prompt.
            let nsError = error as NSError
            if nsError.domain == NSURLErrorDomain
                && (-1200 ... -1001).contains(nsError.code)
            {
                throw ValidationError.localNetworkPermissionNeeded
            }
            throw ValidationError.connectionFailed(error.localizedDescription)
        }
    }

    /// Wait for local network permission to be granted via Bonjour polling.
    /// Returns `true` if permission was granted, `false` if denied.
    func waitForLocalNetworkPermission() async -> Bool {
        await withCheckedContinuation { continuation in
            let checker = LocalNetworkPrivacy()
            self.activeNetworkCheck = checker
            checker.checkAccessState { granted in
                Task { @MainActor in
                    continuation.resume(returning: granted)
                }
            }
        }
    }

    private var activeNetworkCheck: LocalNetworkPrivacy?

    /// Connect to the selected AHP server.
    func connect(debugTrigger: String? = nil) async {
        await connectionSetupTask?.value

        let trigger = debugTrigger ?? "manual connect"

        guard selectedServer != nil else {
            recordConnectionTrigger(trigger, detail: "ignored: no server")
            errorMessage = "No server selected"
            return
        }

        if let activeConnectTask {
            recordConnectionTrigger(trigger, detail: "waiting for existing connect")
            await activeConnectTask.value
            return
        }

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performConnect(debugTrigger: trigger)
        }
        activeConnectTask = task
        await task.value
    }

    private func performConnect(debugTrigger: String) async {
        defer {
            activeConnectTask = nil
            setConnectionStage(.idle)
        }
        recordConnectionTrigger(debugTrigger)

        guard var server = selectedServer else { return }

        // Retry the WebSocket handshake with backoff. Slow / flaky networks
        // routinely fail the first attempt; one transient hiccup shouldn't
        // strand the user on a "Disconnected" home screen requiring a
        // manual tap. Auth-style failures (401/403) are not retried since
        // a fresh attempt would just fail the same way.
        let backoffsNs: [UInt64] = [0, 1_000_000_000, 2_000_000_000, 4_000_000_000]
        setConnectionStage(.opening(attempt: 1, of: backoffsNs.count))

        if let preparedServer = await prepareTunnelServerForConnection(server) {
            server = preparedServer
        } else if server.isTunnel {
            return
        }

        guard let url = URL(string: server.endpointURLString) else {
            errorMessage = "Invalid server URL"
            return
        }

        // For tunnel servers, send the connect access token so the
        // devtunnels.ms relay authenticates the WebSocket upgrade.
        var headers: [String: String] = [:]
        if server.isTunnel, let connectToken = server.connectAccessToken, !connectToken.isEmpty {
            headers["X-Tunnel-Authorization"] = "tunnel \(connectToken)"
        }

        errorMessage = nil

        var lastError: Error?
        for (attempt, delay) in backoffsNs.enumerated() {
            if delay > 0 {
                setConnectionStage(.retrying(
                    attempt: attempt + 1,
                    of: backoffsNs.count,
                    at: now().addingTimeInterval(Double(delay) / 1_000_000_000)
                ))
                try? await Task.sleep(nanoseconds: delay)
            }
            setConnectionStage(.opening(attempt: attempt + 1, of: backoffsNs.count))
            print("[AHP] connect attempt \(attempt + 1)/\(backoffsNs.count) → \(url.host(percentEncoded: false) ?? "?")")
            do {
                let result = try await connection.connect(to: url, headers: headers)
                defaultDirectory = result.defaultDirectory
                automationCapabilities = result.automations
                let triggers = result.completionTriggerCharacters ?? []
                completionTriggers = triggers.isEmpty ? Self.usualCompletionTriggers : triggers
                declaresAccountQuota = result.meta?[AccountQuotaMethod.metaKey] != nil

                // The host may offer display fonts for the scripts it serves
                // (`_meta["ahp-py/fonts"]`, ahp-py's `ext/fonts`): fetch the
                // files, register them in-process, and let text views apply
                // them by range.
                startFontSync(result.meta)

                // Apply initial snapshots — these overwrite matching resources
                // in place rather than requiring a full clear first.
                for snapshot in result.snapshots {
                    applySnapshot(snapshot)
                }
                // The SDK's connect result rebuilds the root from a few fields
                // and drops `_meta`, where ahp-gateway lists its
                // machines. A gateway in front of several machines roots its
                // folders at that list (`ahp-file:///`); only then is there a
                // list to fetch, so only then is the root asked for again,
                // which returns it whole.
                if result.defaultDirectory == FolderURI.gatewayRoot,
                   let root = try? await connection.subscribe(resource: RootResourceURI) {
                    applySnapshot(root)
                }

                // Preemptively forward the user's GitHub token to every
                // agent-declared protected resource, mirroring what
                // vscode-dev does after `initialize`. This avoids the
                // inline "Sign-in required" panel for agents (e.g. Copilot)
                // that accept the same GitHub token already used for the tunnel.
                setConnectionStage(.loadingSessions)
                await pushTokenToProtectedResources()

                // Fetch the lightweight list of session summaries. Full state
                // remains lazy by default; we only prefetch a small bounded set
                // of sessions that are currently active today.
                let serverURIs = await fetchSessionSummaries()
                // The sidebar is current from here; what follows only
                // re-reads sessions, each of which shows its own sync state.
                setConnectionStage(.idle)

                // Prune sessions the server no longer knows about (e.g. after a
                // server restart) — but only if we got a valid list. We do this
                // AFTER populating new data so the UI never flashes empty.
                if !serverURIs.isEmpty {
                    let staleURIs = sessions.keys.filter { !serverURIs.contains($0) }
                    for uri in staleURIs {
                        sessions.removeValue(forKey: uri)
                        staleSessionURIs.remove(uri)
                        syncingSessionURIs.remove(uri)
                        retainedSessionURIs.remove(uri)
                        autoPrefetchedSessionURIs.remove(uri)
                    }
                }

                // A full initialize only refreshes root + summaries. Any cached
                // full session state from a prior connection must be revalidated
                // with a fresh subscribe before we treat it as current again.
                staleSessionURIs.formUnion(sessions.keys)
                staleChatURIs.formUnion(chats.keys)

                // If the selected session was pruned, fall back gracefully.
                if let selected = selectedSessionURI, sessions[selected] == nil {
                    selectedSessionURI = nextSessionURI
                }

                if let selected = selectedSessionURI,
                   sessions[selected] != nil {
                    await refreshSessionIfNeeded(
                        uri: selected,
                        allowReconnect: false,
                        waitForActiveConnect: false
                    )
                }
                recordSuccessfulConnect()
                await reconcileActiveSessionPrefetch()
                return
            } catch {
                lastError = error
                print("[AHP] connect attempt \(attempt + 1) failed: \(error)")
                if !shouldRetryConnect(error: error) || attempt == backoffsNs.count - 1 {
                    break
                }
            }
        }
        if let lastError {
            print("[AHP] connect giving up: \(lastError)")
            errorMessage = lastError.localizedDescription
        }
    }

    /// Returns `false` for errors where retrying would obviously fail the same
    /// way (bad URL, auth rejection, protocol-version mismatch). All other
    /// transport-level errors are considered transient and worth retrying.
    private func shouldRetryConnect(error: Error) -> Bool {
        if let connErr = error as? AHPConnection.ConnectionError {
            switch connErr {
            case .requestFailed(let code, _):
                return !(code == 401 || code == 403)
            case .unsupportedProtocolVersion, .authRequired, .serverRejected:
                return false
            default:
                return true
            }
        }
        return true
    }

    /// Reconnect after an unexpected disconnect, preserving the `serverSeq` delta so the server
    /// can replay only the actions missed during the outage. Falls back to a full `connect()` if
    /// no prior connection state is available or if the reconnect handshake itself fails.
    func reconnect(refreshSummaries: Bool = true, debugTrigger: String? = nil) async {
        let trigger = debugTrigger ?? "manual reconnect"

        if let activeConnectTask {
            recordConnectionTrigger(trigger, detail: "waiting for active connect")
            await activeConnectTask.value
            return
        }

        if let activeReconnectTask {
            recordConnectionTrigger(trigger, detail: "waiting for existing reconnect")
            await activeReconnectTask.value
            return
        }

        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performReconnect(refreshSummaries: refreshSummaries, debugTrigger: trigger)
        }
        activeReconnectTask = task
        await task.value
    }

    private func performReconnect(refreshSummaries: Bool, debugTrigger: String) async {
        await connectionSetupTask?.value

        recordConnectionTrigger(debugTrigger, detail: "starting reconnect")

        guard var server = selectedServer,
              var url = URL(string: server.endpointURLString) else {
            activeReconnectTask = nil
            return
        }

        setReconnectInFlight(true)
        setConnectionStage(.opening(attempt: 1, of: 1))
        defer {
            setReconnectInFlight(false)
            setConnectionStage(.idle)
            activeReconnectTask = nil
        }

        if let preparedServer = await prepareTunnelServerForConnection(server) {
            server = preparedServer
            guard let updatedURL = URL(string: server.endpointURLString) else {
                errorMessage = "Invalid server URL"
                return
            }
            url = updatedURL
        } else if server.isTunnel {
            return
        }

        // Build tunnel auth headers if needed
        var headers: [String: String] = [:]
        if server.isTunnel, let connectToken = server.connectAccessToken, !connectToken.isEmpty {
            headers["X-Tunnel-Authorization"] = "tunnel \(connectToken)"
        }

        let canReconnect = await connection.canReconnect
        if canReconnect {
            do {
                errorMessage = nil
                let result = try await connection.reconnect(to: url, headers: headers)
                applyReconnectResult(result)
                await syncFonts(afterReconnect: result)
                // A host that refused the `reconnect` was initialized afresh.
                declaresAccountQuota = await connection.handshakeMeta?[AccountQuotaMethod.metaKey] != nil
                setConnectionStage(refreshSummaries ? .loadingSessions : .idle)
                recordSuccessfulReconnect()
                // Re-push the token after reconnect in case the server lost
                // session-bound auth state across the outage.
                await pushTokenToProtectedResources()
                if refreshSummaries {
                    // Refresh the summary cache for any sessions that appeared
                    // while we were offline. The replay/snapshot pipeline keeps
                    // already-subscribed sessions live; this catches the rest.
                    do {
                        _ = try await fetchSessionSummariesOnce()
                        setConnectionStage(.idle)
                        await reconcileActiveSessionPrefetch()
                    } catch {
                        errorMessage = error.localizedDescription
                    }
                }
                return
            } catch {
                // Reconnect handshake failed (server restarted, etc.) — fall through to a
                // full initialize so the user isn't left in a broken state.
            }
        }

        await connect(debugTrigger: "\(debugTrigger) fallback connect")
    }

    /// Reconnect only when the connection is currently down (e.g. after the app returns to the
    /// foreground). Safe to call at any time; it's a no-op when already connected.
    func reconnectIfNeeded(debugTrigger: String? = nil) async {
        let trigger = debugTrigger ?? "reconnect if needed"

        guard selectedServer != nil else {
            recordConnectionTrigger(trigger, detail: "ignored: no server")
            return
        }
        guard connectionState == .disconnected else {
            recordConnectionTrigger(trigger, detail: "ignored: state \(connectionStatusLabel(connectionState))")
            return
        }
        let canReconnect = await connection.canReconnect
        guard canReconnect else {
            recordConnectionTrigger(trigger, detail: "ignored: no reconnect state")
            return
        }
        await reconnect(debugTrigger: trigger)
    }

    /// Apply a `ReconnectResult` to the current app state.
    ///
    /// - For `.replay`: each missed `ActionEnvelope` is applied in `serverSeq` order, giving the
    ///   same outcome as if the actions had arrived in real time.
    /// - For `.snapshot`: each snapshot replaces the corresponding resource's state wholesale.
    func applyReconnectResult(_ result: ReconnectResult) {
        staleSessionURIs.removeAll()
        staleChatURIs.removeAll()
        switch result {
        case .replay(let r):
            for envelope in r.actions {
                handleAction(envelope)
            }
        case .snapshot(let r):
            for snapshot in r.snapshots {
                applySnapshot(snapshot)
            }
        }
    }

    /// Fetch the list of session summaries from the server.
    ///
    /// This populates `sessionSummariesCache` so the sidebar can render
    /// hundreds of sessions without paying for per-session `subscribe`
    /// round-trips. Full session state is still lazy by default; only the
    /// selected session and a small bounded set of active-today sessions are
    /// subscribed in the background.
    ///
    /// Returns the set of session URIs known to the server, so the caller can
    /// prune any local state for sessions that have disappeared.
    @discardableResult
    func fetchSessionSummaries() async -> Set<String> {
        do {
            return try await fetchSessionSummariesOnce()
        } catch {
            // Non-fatal: sessions may not be available yet
            print("[AHP] Failed to fetch sessions: \(error)")
            return []
        }
    }

    func refreshSessionSummaries(debugTrigger: String? = nil) async {
        recordConnectionTrigger(debugTrigger ?? "refresh summaries")
        do {
            _ = try await fetchSessionSummariesOnce()
            await reconcileActiveSessionPrefetch()
            errorMessage = nil
        } catch {
            guard shouldRecoverFromTransportError(error) else {
                errorMessage = error.localizedDescription
                return
            }

            await reconnect(debugTrigger: "refresh summaries recovery")
            if connectionState != .connected && errorMessage == nil {
                errorMessage = error.localizedDescription
            }
        }
    }

    /// Disconnect from the server.
    func disconnect() async {
        fontSyncTask?.cancel()
        await connection.disconnect()
        sessions.removeAll()
        staleSessionURIs.removeAll()
        syncingSessionURIs.removeAll()
        retainedSessionURIs.removeAll()
        autoPrefetchedSessionURIs.removeAll()
        answersAwaited.removeAll()
        sessionSummariesCache.removeAll()
        sessionsRequiringAuth.removeAll()
        authRequiredResources.removeAll()
        authenticatingSessions.removeAll()
        sessionSharing.removeAll()
        changesets.removeAll()
        automations = nil
        automationCapabilities = nil
        completionTriggers = Self.usualCompletionTriggers
        declaresAccountQuota = false
        modelResponses.removeAll()
        selectedSessionURI = nil
        rootState = RootState(agents: [])
        setReconnectInFlight(false)
    }

    // MARK: - Session Management

    /// Create a new session with the given agent provider, model, and optional working directory.
    ///
    /// `config` is what the user chose from ``resolveSessionConfig(provider:workingDirectory:values:)``.
    /// Some hosts read it only here — the Claude Code host fixes its permission
    /// mode for the session's life — so it cannot be deferred to a later
    /// `session/configChanged`.
    func createSession(
        provider: String,
        model: String? = nil,
        workingDirectory: String? = nil,
        config: [String: AnyCodable] = [:]
    ) async {
        let sessionId = UUID().uuidString
        let uri = "\(provider):/\(sessionId)"
        do {
            try await connection.createSession(params: CreateSessionParams(
                channel: uri,
                provider: provider,
                workingDirectories: workingDirectory.map { [$0] },
                config: config.isEmpty ? nil : config
            ))
            // The model is chosen per message now, not per session: remember
            // it so ``sendMessage(_:attachments:)`` stamps it on each turn.
            if let model {
                selectedModelIds[uri] = model
            }

            // Subscribe to the new session
            if let snapshot = try await connection.subscribe(resource: uri) {
                applySnapshot(snapshot, as: .session)
            }
            retainedSessionURIs.insert(uri)
            autoPrefetchedSessionURIs.remove(uri)
            selectedSessionURI = uri
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// The settings `provider` offers a new session, given the values chosen so
    /// far, or nil if the host could not answer (the sheet then just omits them).
    func resolveSessionConfig(
        provider: String,
        workingDirectory: String?,
        values: [String: AnyCodable]
    ) async -> ResolveSessionConfigResult? {
        do {
            return try await connection.resolveSessionConfig(
                provider: provider,
                workingDirectory: workingDirectory,
                config: values
            )
        } catch {
            print("[AHP] resolveSessionConfig failed: \(error)")
            return nil
        }
    }

    /// Dispose the given session.
    func disposeSession(uri: String) async {
        do {
            try await connection.disposeSession(session: uri)
            try await connection.unsubscribe(resource: uri)
            dropChats(forSession: uri)
            selectedChatURIs.removeValue(forKey: uri)
            sessions.removeValue(forKey: uri)
            staleSessionURIs.remove(uri)
            syncingSessionURIs.remove(uri)
            retainedSessionURIs.remove(uri)
            autoPrefetchedSessionURIs.remove(uri)
            sessionSummariesCache.removeValue(forKey: uri)
            sessionsRequiringAuth.remove(uri)
            authRequiredResources.removeValue(forKey: uri)
            authenticatingSessions.remove(uri)
            if selectedSessionURI == uri {
                selectedSessionURI = nextSessionURI
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Give a session a new title. A blank one, or the one it has, does nothing.
    func renameSession(uri: String, to title: String) async {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty, title != sessionSummaries.first(where: { $0.resource == uri })?.title else { return }
        await changeSession(uri: uri, .sessionTitleChanged(SessionTitleChangedAction(
            type: .sessionTitleChanged, title: title
        )))
    }

    /// File a session away, or bring it back.
    func setArchived(_ archived: Bool, uri: String) async {
        await changeSession(uri: uri, .sessionIsArchivedChanged(SessionIsArchivedChangedAction(
            type: .sessionIsArchivedChanged, isArchived: archived
        )))
    }

    /// Send a change to a session, open here or not. The list changes when the
    /// host says so, not before.
    ///
    /// A host answers an action on its channel, a refusal included, so a
    /// session that is only in the list is followed until the answer is in.
    private func changeSession(uri: String, _ action: StateAction) async {
        do {
            if sessions[uri] == nil {
                // Once: subscribing again gives a new snapshot, and an answer
                // on its way can end up in that instead of arriving.
                if answersAwaited[uri] == nil {
                    _ = try await connection.subscribe(resource: uri)
                }
                answersAwaited[uri, default: 0] += 1
            }
            try await connection.dispatchAction(action, channel: uri)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Stop following a session once all its answers are in, unless it was
    /// opened or prefetched meanwhile.
    private func answerArrived(from uri: String) {
        guard let waiting = answersAwaited[uri] else { return }
        answersAwaited[uri] = waiting > 1 ? waiting - 1 : nil
        guard waiting == 1, sessions[uri] == nil, !syncingSessionURIs.contains(uri),
              !retainedSessionURIs.contains(uri), !autoPrefetchedSessionURIs.contains(uri) else { return }
        Task { @MainActor [weak self] in
            try? await self?.connection.unsubscribe(resource: uri)
        }
    }

    /// Select a session by its URI.
    func selectSession(uri: String, debugTrigger: String? = nil) async {
        recordConnectionTrigger(debugTrigger ?? "open session")
        retainedSessionURIs.insert(uri)
        autoPrefetchedSessionURIs.remove(uri)

        if sessions[uri] != nil {
            selectedSessionURI = uri
        }

        if needsSessionRefresh(uri: uri) {
            let refreshed = await refreshSessionIfNeeded(uri: uri, allowReconnect: true)
            guard refreshed else { return }
        }
        selectedSessionURI = uri
    }

    // MARK: - Conversation

    /// Send a user message to the current session's chat.
    ///
    /// The dispatch shape depends on whether a turn is already running:
    ///
    /// - **Idle chat** (no `activeTurn`) — dispatch `chat/turnStarted`
    ///   directly with a fresh `turnId`. This is the canonical "user sent a
    ///   message; server starts processing" path per the actions guide. It also
    ///   means the optimistic UI shows the message as the active turn
    ///   immediately, instead of briefly flashing as "queued" while waiting for
    ///   the server to consume a pending entry — important on slow or flaky
    ///   networks where that round-trip can be noticeable (or stuck).
    /// - **Turn in progress** — dispatch `chat/pendingMessageSet` with
    ///   ``PendingMessageKind/queued``. The message stays in the queue and the
    ///   server auto-starts it after the current turn completes, emitting a
    ///   `chat/turnStarted` with `queuedMessageId` linking back to the entry.
    /// When a message sent during a turn reaches the agent — Claude Code's own
    /// queue priorities.
    enum Delivery: String, CaseIterable, Identifiable {
        /// Stop the turn and send this instead.
        case now
        /// Join the turn in flight at its next tool call (steering).
        case next
        /// Run as its own turn once this one finishes (queued).
        case later

        var id: String { rawValue }
    }

    func sendMessage(
        _ text: String,
        attachments: [MessageAttachment]? = nil,
        delivery: Delivery = .next
    ) async {
        guard let uri = selectedSessionURI, let chatURI = currentChatURI,
              !isCurrentChatReadOnly else { return }
        // Its agent would work, and ask, where nobody is looking.
        if isArchived(uri) { await setArchived(false, uri: uri) }
        let modelSelection = selectedModelIds[uri].map { ModelSelection(id: $0) }
        let message = Message(
            text: text,
            origin: MessageOrigin(kind: .user),
            attachments: attachments,
            model: modelSelection
        )
        let hasActiveTurn = chats[chatURI]?.activeTurn != nil
        let steerOnly = isCurrentChatSteerOnly
        // A steer-only chat rejects new turns and queued messages.
        if steerOnly && !hasActiveTurn { return }
        let delivery = steerOnly ? .next : delivery

        let action: StateAction
        if hasActiveTurn {
            // Now = queue it, then stop the turn: the host runs the queue as
            // soon as the chat is idle, so it goes next either way.
            action = .chatPendingMessageSet(ChatPendingMessageSetAction(
                type: .chatPendingMessageSet,
                kind: delivery == .next ? .steering : .queued,
                id: UUID().uuidString,
                message: message
            ))
            await dispatchChatAction(action, chatURI: chatURI)
            if delivery == .now {
                await cancelTurn()
            }
            return
        } else {
            action = .chatTurnStarted(ChatTurnStartedAction(
                type: .chatTurnStarted,
                turnId: UUID().uuidString,
                startedAt: AHPTimestamp.string(from: currentDateProvider()),
                message: message
            ))
        }

        // Optimistically apply the action locally so the message appears
        // immediately — either as the active turn (idle case) or as a queued
        // entry (turn-in-progress case). The server will echo the action back
        // and, for the queued case, follow up with `pendingMessageRemoved` +
        // `turnStarted` once it consumes the queue.
        await dispatchChatAction(action, chatURI: chatURI)
    }

    /// Suggestions for the message being typed in the current chat. None when
    /// the host cannot say: typing on works without them.
    func completions(for message: TypedMessage) async -> [CompletionItem] {
        guard connectionState == .connected, let chat = currentChatURI else { return [] }
        do {
            guard let items = try await connection.completions(chat: chat, message: message) else {
                completionTriggers = []
                return []
            }
            return items
        } catch {
            print("[AHP] completions failed: \(error)")
            return []
        }
    }

    /// Take back a message still waiting in the current chat.
    func removePendingMessage(kind: PendingMessageKind, id: String) async {
        guard let chatURI = currentChatURI else { return }
        await dispatchChatAction(
            .chatPendingMessageRemoved(ChatPendingMessageRemovedAction(
                type: .chatPendingMessageRemoved,
                kind: kind,
                id: id
            )),
            chatURI: chatURI
        )
    }

    /// Cancel the active turn in the current chat.
    func cancelTurn() async {
        guard let chatURI = currentChatURI,
              let turn = chats[chatURI]?.activeTurn else { return }
        // `duration` is required on the wire: time since the turn started.
        let started = AHPTimestamp.date(from: turn.startedAt) ?? currentDateProvider()
        let duration = max(0, Int(currentDateProvider().timeIntervalSince(started) * 1000))
        let action = StateAction.chatTurnCancelled(ChatTurnCancelledAction(
            type: .chatTurnCancelled,
            turnId: turn.id,
            duration: duration
        ))
        await dispatchChatAction(action, chatURI: chatURI)
    }

    /// The turn the host would resume in `chat`, if any. Mirrors the package
    /// reducer's `chatTurnResume` guard, which silently ignores anything else:
    /// no active turn, the turn is the last one, it ended in `.error`, and its
    /// last part is an error the host marked `resumable` (keyed on that flag,
    /// never on the error type).
    static func resumableTurnID(in chat: ChatState) -> String? {
        guard chat.activeTurn == nil,
              let turn = chat.turns.last,
              turn.state == .error,
              case .error(let part) = turn.responseParts.last,
              part.resumable == true
        else { return nil }
        return turn.id
    }

    /// The resumable turn in the chat at `uri`, if it is subscribed.
    func resumableTurnID(inChat uri: String) -> String? {
        chats[uri].flatMap(Self.resumableTurnID(in:))
    }

    /// Resume the current chat's turn that a host restart cut off.
    func resumeTurn() async {
        guard !isCurrentChatReadOnly,
              let chatURI = currentChatURI,
              let turnId = resumableTurnID(inChat: chatURI) else { return }
        let action = StateAction.chatTurnResume(ChatTurnResumeAction(
            type: .chatTurnResume,
            turnId: turnId
        ))
        await dispatchChatAction(action, chatURI: chatURI)
    }

    /// Where a change to a config property is written.
    enum ConfigWriteTarget: Equatable {
        case chat, session, none
    }

    /// The channel a change to `schema`'s property belongs on: the chat when
    /// the property is chat-mutable, else the session when session-mutable,
    /// else nowhere. Read-only properties are never written.
    static func configWriteTarget(for schema: SessionConfigPropertySchema?) -> ConfigWriteTarget {
        guard let schema, schema.readOnly != true else { return .none }
        if schema.chatMutable == true { return .chat }
        if schema.sessionMutable == true { return .session }
        return .none
    }

    /// A config value as a chat sees it: the chat's own value if it has one,
    /// else the session's.
    static func effectiveConfigValue(
        _ key: String,
        chatValues: [String: AnyCodable]?,
        sessionValues: [String: AnyCodable]?
    ) -> AnyCodable? {
        chatValues?[key] ?? sessionValues?[key]
    }

    /// The effective value of `key` for the chat at `chatURI` (the current
    /// session's own value when the chat does not override it).
    func effectiveConfigValue(_ key: String, chatURI: String?) -> AnyCodable? {
        Self.effectiveConfigValue(
            key,
            chatValues: chatURI.flatMap { chats[$0]?.config?.values },
            sessionValues: currentSession?.config?.values
        )
    }

    /// Update a config value where its schema says it can change: on the
    /// current chat, else on the current session.
    func setConfigValue(property: String, value: AnyCodable) async {
        let schema = currentSession?.config?.schema.properties[property]
        switch Self.configWriteTarget(for: schema) {
        case .chat:
            guard let chatURI = currentChatURI else { return }
            if effectiveConfigValue(property, chatURI: chatURI) == value { return }
            let action = StateAction.chatConfigChanged(ChatConfigChangedAction(
                type: .chatConfigChanged,
                config: [property: value]
            ))
            await dispatchChatAction(action, chatURI: chatURI)
        case .session:
            await setSessionConfigValue(property: property, value: value)
        case .none:
            break
        }
    }

    /// Update a mutable session config value for the current session.
    func setSessionConfigValue(property: String, value: AnyCodable) async {
        guard let uri = selectedSessionURI,
              let config = sessions[uri]?.config,
              let schema = config.schema.properties[property],
              schema.sessionMutable == true,
              schema.readOnly != true else { return }

        if config.values[property] == value {
            return
        }

        let action = StateAction.sessionConfigChanged(SessionConfigChangedAction(
            type: .sessionConfigChanged,
            config: [property: value]
        ))

        applySessionAction(action, sessionURI: uri)
        do {
            try await connection.dispatchAction(action, channel: uri)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Approve a tool call.
    func approveToolCall(
        toolCallId: String,
        turnId: String,
        editedToolInput: String? = nil,
        selectedOptionId: String? = nil
    ) async {
        guard let chatURI = currentChatURI else { return }
        let action = StateAction.chatToolCallConfirmed(ChatToolCallConfirmedAction(
            turnId: turnId,
            toolCallId: toolCallId,
            approved: true,
            confirmed: .userAction,
            editedToolInput: editedToolInput,
            selectedOptionId: selectedOptionId
        ))
        await dispatchChatAction(action, chatURI: chatURI)
    }

    /// Deny a tool call.
    func denyToolCall(
        toolCallId: String,
        turnId: String,
        reason: String? = nil,
        selectedOptionId: String? = nil
    ) async {
        guard let chatURI = currentChatURI else { return }
        let action = StateAction.chatToolCallConfirmed(ChatToolCallConfirmedAction(
            turnId: turnId,
            toolCallId: toolCallId,
            approved: false,
            reason: .denied,
            reasonMessage: reason.map { .string($0) },
            selectedOptionId: selectedOptionId
        ))
        await dispatchChatAction(action, chatURI: chatURI)
    }

    /// Accept a finished tool call's result, or reject it so the agent does not
    /// get to use it.
    func confirmToolCallResult(toolCallId: String, turnId: String, approved: Bool) async {
        guard let chatURI = currentChatURI else { return }
        let action = StateAction.chatToolCallResultConfirmed(ChatToolCallResultConfirmedAction(
            turnId: turnId,
            toolCallId: toolCallId,
            type: .chatToolCallResultConfirmed,
            approved: approved
        ))
        await dispatchChatAction(action, chatURI: chatURI)
    }

    // MARK: - Input Requests

    /// Update a draft or submitted answer for a question on an input request.
    func setInputAnswer(requestId: String, questionId: String, answer: ChatInputAnswer?) async {
        guard let chatURI = currentChatURI else { return }
        let action = StateAction.chatInputAnswerChanged(ChatInputAnswerChangedAction(
            type: .chatInputAnswerChanged,
            requestId: requestId,
            questionId: questionId,
            answer: answer
        ))
        await dispatchChatAction(action, chatURI: chatURI)
    }

    /// Complete an input request with the given response.
    func completeInputRequest(
        requestId: String,
        response: ChatInputResponseKind,
        answers: [String: ChatInputAnswer]? = nil
    ) async {
        guard let chatURI = currentChatURI else { return }
        let action = StateAction.chatInputCompleted(ChatInputCompletedAction(
            type: .chatInputCompleted,
            requestId: requestId,
            response: response,
            answers: answers
        ))
        await dispatchChatAction(action, chatURI: chatURI)
    }

    /// Apply `action` to the local chat optimistically, then send it.
    private func dispatchChatAction(_ action: StateAction, chatURI: String) async {
        applyChatAction(action, chatURI: chatURI)
        do {
            try await connection.dispatchAction(action, channel: chatURI)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    /// Change the model for the current session.
    ///
    /// The protocol no longer tracks a session-level model — model is now chosen
    /// per {@link Message} — so the app records the user's choice locally and
    /// stamps it onto outgoing messages via ``sendMessage(_:attachments:)``.
    func changeModel(_ modelId: String) async {
        guard let uri = selectedSessionURI else { return }
        selectedModelIds[uri] = modelId
    }

    /// The model id the user has selected for `uri`, if any.
    func selectedModelId(for uri: String) -> String? {
        selectedModelIds[uri]
    }

    // MARK: - Private: State Management

    /// Apply a subscribe or reconnect snapshot. `kind` is what the app
    /// subscribed to; without it, the table the channel is already in says.
    /// Either way an `.unknown` state is read as that kind (see
    /// ``ChannelKind``), never judged by the URI's scheme.
    func applySnapshot(_ snapshot: Snapshot, as kind: ChannelKind? = nil) {
        let snapshot = snapshot.resolved(as: kind ?? knownKind(of: snapshot.resource))
        switch snapshot.state {
        case .root(let state):
            rootState = state
        case .session(let state):
            sessions[snapshot.resource] = state
            staleSessionURIs.remove(snapshot.resource)
            syncingSessionURIs.remove(snapshot.resource)
            syncChatSubscription(forSession: snapshot.resource)
        case .chat(let state):
            chats[snapshot.resource] = state
            staleChatURIs.remove(snapshot.resource)
        case .terminal(let state):
            terminals[snapshot.resource] = state
        case .changeset(let state):
            changesets[snapshot.resource] = state
        case .automations(let state):
            automations = state
        default:
            // resource watch, annotations: this app subscribes to neither.
            break
        }
    }

    /// The kind of a channel the app already holds or is subscribing to.
    private func knownKind(of uri: String) -> ChannelKind? {
        if chats[uri] != nil || subscribingChats.contains(uri) { return .chat }
        if terminals[uri] != nil || subscribingTerminals.contains(uri) { return .terminal }
        if openChangesets.contains(uri) { return .changeset }
        if sessions[uri] != nil || syncingSessionURIs.contains(uri) { return .session }
        return nil
    }

    /// Route an incoming action by the channel it was published on.
    ///
    /// Routing is on which table the channel was registered in, never on the
    /// URI's scheme: hosts mint session and chat URIs of their own choosing
    /// (VS Code uses `<provider>:/<uuid>` for sessions), so a prefix test binds
    /// nothing and silently freezes state.
    func handleAction(_ envelope: ActionEnvelope) {
        let action = envelope.action
        let channel = envelope.channel
        print("[AHP] Received action: \(action), serverSeq: \(envelope.serverSeq), channel: \(channel)")

        if envelope.origin?.clientId == connection.clientId {
            answerArrived(from: channel)
        }

        // A rejected action changed nothing on the host, so it changes nothing
        // here either (upstream fixed its state mirrors the same way, #586).
        // An action of ours that was refused says why.
        if let reason = envelope.rejectionReason {
            if envelope.origin?.clientId == connection.clientId {
                errorMessage = "The host refused that: \(reason)"
            }
            return
        }

        if applyModelResponseAction(action, channel: channel) {
            return
        }
        if channel == AutomationsChannel.uri {
            if let state = automations {
                automations = automationReducer(state: state, action: action)
            }
            return
        }
        if channel == "ahp-root://" {
            rootState = rootReducer(state: rootState, action: action)
            return
        }
        if chats[channel] != nil {
            applyChatAction(action, chatURI: channel)
            return
        }
        if let state = terminals[channel] {
            terminals[channel] = terminalReducer(state: state, action: action)
            return
        }
        if let state = changesets[channel] {
            changesets[channel] = changesetReducer(state: state, action: action)
            return
        }
        applyToSummary(action, uri: channel)
        if sessions[channel] != nil {
            staleSessionURIs.remove(channel)
            syncingSessionURIs.remove(channel)
            applySessionAction(action, sessionURI: channel)
            return
        }
        if sessionSummariesCache[channel] != nil { return }
        print("[AHP] WARNING: action on unknown channel \(channel), dropping: \(action)")
    }

    /// Titles and the archived flag also live in the list, which hosts update
    /// with a notification of its own; this does not wait for that one.
    private func applyToSummary(_ action: StateAction, uri: String) {
        switch action {
        case .sessionTitleChanged(let change):
            sessionSummariesCache[uri]?.title = change.title
        case .sessionIsArchivedChanged(let change):
            if change.isArchived {
                sessionSummariesCache[uri]?.status.insert(.isArchived)
            } else {
                sessionSummariesCache[uri]?.status.remove(.isArchived)
            }
        default:
            break
        }
    }

    private func applySessionAction(_ action: StateAction, sessionURI: String) {
        guard var state = sessions[sessionURI] else {
            print("[AHP] WARNING: No session found for URI \(sessionURI), dropping action: \(action)")
            return
        }
        sessionReducer_.reduce(into: &state, action: action)
        sessions[sessionURI] = state
        // `session/defaultChatChanged` (or a chat being added) can name a
        // different chat than the one we hold.
        syncChatSubscription(forSession: sessionURI)
    }

    private func applyChatAction(_ action: StateAction, chatURI: String) {
        guard let state = chats[chatURI] else {
            print("[AHP] WARNING: No chat found for URI \(chatURI), dropping action: \(action)")
            return
        }
        chats[chatURI] = chatReducer(state: state, action: action)
    }

    /// The chat a session's conversation should be read from: the one the user
    /// opened while the session still lists it, else its declared default, or
    /// failing that its first chat.
    private func conversationChatURI(forSession uri: String) -> String? {
        guard let session = sessions[uri] else { return nil }
        if let selected = selectedChatURIs[uri] {
            if session.chats.contains(where: { $0.resource == selected }) {
                return selected
            }
            selectedChatURIs.removeValue(forKey: uri)
        }
        return session.defaultChat ?? session.chats.first?.resource
    }

    /// Open `chatURI` in the selected session in place of the chat shown now;
    /// nil goes back to the default chat. A chat the session does not list is
    /// ignored, so a stale link cannot strand the view on nothing.
    func selectChat(_ chatURI: String?) {
        guard let sessionURI = selectedSessionURI, let session = sessions[sessionURI] else { return }
        if let chatURI, chatURI != session.defaultChat {
            guard session.chats.contains(where: { $0.resource == chatURI }) else { return }
            selectedChatURIs[sessionURI] = chatURI
        } else {
            selectedChatURIs.removeValue(forKey: sessionURI)
        }
        syncChatSubscription(forSession: sessionURI)
    }

    /// Keep exactly one chat subscribed per subscribed session: the one
    /// ``conversationChatURI(forSession:)`` names. Subscribes it when it first
    /// appears or changes, and drops the one it replaced.
    private func syncChatSubscription(forSession sessionURI: String) {
        let desired = conversationChatURI(forSession: sessionURI)
        let current = sessionChatURIs[sessionURI]
        let resubscribe = desired.map(staleChatURIs.contains) ?? false
        guard desired != current || resubscribe else { return }

        if let current, current != desired {
            dropChat(current)
        }
        sessionChatURIs[sessionURI] = desired
        guard let desired, chats[desired] == nil || resubscribe, !subscribingChats.contains(desired) else { return }

        subscribingChats.insert(desired)
        Task { @MainActor [weak self] in
            guard let self else { return }
            defer { self.subscribingChats.remove(desired) }
            do {
                if let snapshot = try await self.connection.subscribe(resource: desired) {
                    // The session may have moved on while we waited.
                    guard self.sessionChatURIs.values.contains(desired) else {
                        try? await self.connection.unsubscribe(resource: desired)
                        return
                    }
                    self.applySnapshot(snapshot, as: .chat)
                }
            } catch {
                self.errorMessage = error.localizedDescription
            }
        }
    }

    /// Forget a session's chat, unsubscribing it on the server.
    private func dropChats(forSession sessionURI: String) {
        guard let chatURI = sessionChatURIs.removeValue(forKey: sessionURI) else { return }
        dropChat(chatURI)
    }

    private func dropChat(_ chatURI: String) {
        staleChatURIs.remove(chatURI)
        guard chats.removeValue(forKey: chatURI) != nil else { return }
        Task { @MainActor [weak self] in
            try? await self?.connection.unsubscribe(resource: chatURI)
        }
    }

    func handleNotification(_ notification: AHPNotification) {
        switch notification {
        case .sessionAdded(let note):
            // Track the new session in the summary cache so it appears in the
            // sidebar immediately. A later bounded reconciliation pass decides
            // whether it also deserves a background subscription.
            sessionSummariesCache[note.summary.resource] = note.summary
            Task { @MainActor [weak self] in
                await self?.reconcileActiveSessionPrefetch()
            }
        case .sessionRemoved(let note):
            dropChats(forSession: note.session)
            selectedChatURIs.removeValue(forKey: note.session)
            sessions.removeValue(forKey: note.session)
            staleSessionURIs.remove(note.session)
            syncingSessionURIs.remove(note.session)
            retainedSessionURIs.remove(note.session)
            autoPrefetchedSessionURIs.remove(note.session)
            sessionSummariesCache.removeValue(forKey: note.session)
            if selectedSessionURI == note.session {
                selectedSessionURI = nextSessionURI
            }
            Task { @MainActor [weak self] in
                await self?.reconcileActiveSessionPrefetch()
            }
        case .sessionSummaryChanged(let note):
            // Keep the cache fresh for sessions we haven't subscribed to.
            // For subscribed sessions, the live `summary` is already updated
            // by the per-action reducers (titleChanged, turnStarted, etc.) and
            // wins in the merged `sessionSummaries`, so we still update the
            // cache here as a fallback in case the user later unsubscribes.
            applySummaryChange(uri: note.session, changes: note.changes)
            Task { @MainActor [weak self] in
                await self?.reconcileActiveSessionPrefetch()
            }
        case .authRequired(let note):
            // `resource` is the protected resource identifier (an agent
            // provider URI). Map it onto any sessions that use that agent so
            // the chat view can show an inline sign-in panel instead of the
            // notification surfacing as a blocking error modal.
            //
            // Since 0.9.0 the notification names the channel it applies to,
            // and `resource` is the full protected-resource metadata, which
            // also feeds the sign-in panel.
            let resourceId = note.resource.resource
            let affected: [String]
            if sessions[note.channel] != nil || sessionSummariesCache[note.channel] != nil {
                affected = [note.channel]
            } else {
                affected = sessionSummariesCache.values
                    .filter { $0.provider == resourceId }
                    .map { $0.resource }
            }
            if affected.isEmpty {
                // Connection-level requirement with no specific session bound.
                sessionsRequiringAuth.insert(resourceId)
                authRequiredResources[resourceId] = [note.resource]
            } else {
                sessionsRequiringAuth.formUnion(affected)
                for uri in affected {
                    authRequiredResources[uri] = [note.resource]
                }
            }
        }
    }

    /// Apply a `PartialSessionSummary` patch to the cached summary for `uri`.
    /// Identity fields (`resource`, `provider`, `createdAt`) are intentionally
    /// not mutable — receivers must ignore them per the protocol spec.
    private func applySummaryChange(uri: String, changes: PartialSessionSummary) {
        guard var summary = sessionSummariesCache[uri] else { return }
        if let v = changes.title { summary.title = v }
        if let v = changes.status { summary.status = v }
        if let v = changes.modifiedAt { summary.modifiedAt = v }
        // Optional fields: presence in the patch always means "set to this
        // value" (including nil to clear). We only get a non-nil here when the
        // sender included the field, but since the generated type collapses
        // "absent" and "explicit null" both to `nil`, treat any nil here as
        // "no change" — clearing these fields is rare and the next full
        // listSessions() would correct it anyway.
        if let v = changes.activity { summary.activity = v }
        if let v = changes.project { summary.project = v }
        if let v = changes.annotations { summary.annotations = v }
        if let v = changes.workingDirectories { summary.workingDirectories = v }
        if let v = changes.chats { summary.chats = v }
        if let v = changes.defaultChat { summary.defaultChat = v }
        sessionSummariesCache[uri] = summary
    }

    private func fetchSessionSummariesOnce() async throws -> Set<String> {
        let summaries = try await connection.listSessions()
        sessionDebugStatus.lastSessionSummariesFetchAt = now()
        let serverURIs = Set(summaries.map(\.resource))

        // Replace the cache wholesale — the server's list is authoritative.
        // Subscribed sessions retain their live state in `sessions`; the
        // merged `sessionSummaries` computed property layers them on top.
        var cache: [String: SessionSummary] = [:]
        cache.reserveCapacity(summaries.count)
        for summary in summaries {
            cache[summary.resource] = summary
        }
        sessionSummariesCache = cache

        return serverURIs
    }

    private func needsSessionRefresh(uri: String) -> Bool {
        sessions[uri] == nil || staleSessionURIs.contains(uri)
    }

    private func startOfCurrentDay() -> Date {
        Calendar.current.startOfDay(for: currentDateProvider())
    }

    private func autoPrefetchCandidateSessionURIs() -> [String] {
        let startOfDay = startOfCurrentDay()
        return sessionSummaries
            .filter { summary in
                summary.status.isWorking &&
                    (AHPTimestamp.date(from: summary.modifiedAt) ?? .distantPast) >= startOfDay &&
                    summary.resource != selectedSessionURI &&
                    !retainedSessionURIs.contains(summary.resource)
            }
            .prefix(activeSessionPrefetchLimit)
            .map(\.resource)
    }

    private func reconcileActiveSessionPrefetch() async {
        let targetURIs = Set(autoPrefetchCandidateSessionURIs())

        for uri in autoPrefetchedSessionURIs.subtracting(targetURIs) {
            do {
                try await connection.unsubscribe(resource: uri)
            } catch {
                errorMessage = error.localizedDescription
            }
            autoPrefetchedSessionURIs.remove(uri)
            staleSessionURIs.remove(uri)
            syncingSessionURIs.remove(uri)
            dropChats(forSession: uri)
            sessions.removeValue(forKey: uri)
        }

        for uri in autoPrefetchCandidateSessionURIs() {
            let refreshed = await refreshSessionIfNeeded(
                uri: uri,
                allowReconnect: false,
                waitForActiveConnect: false
            )
            if refreshed {
                autoPrefetchedSessionURIs.insert(uri)
            }
        }
    }

    @discardableResult
    private func refreshSessionIfNeeded(
        uri: String,
        allowReconnect: Bool,
        waitForActiveConnect: Bool = true
    ) async -> Bool {
        if waitForActiveConnect, let activeConnectTask {
            await activeConnectTask.value
        }

        guard needsSessionRefresh(uri: uri) else { return true }

        syncingSessionURIs.insert(uri)
        defer { syncingSessionURIs.remove(uri) }

        do {
            if let snapshot = try await connection.subscribe(resource: uri) {
                applySnapshot(snapshot, as: .session)
            }
            sessionDebugStatus.lastSessionRefreshAt = now()
            sessionDebugStatus.lastSessionRefreshURI = uri
            sessionsRequiringAuth.remove(uri)
            authRequiredResources.removeValue(forKey: uri)
            errorMessage = nil
            return true
        } catch {
            if isAuthRequiredError(error) {
                markAuthRequired(uri: uri, error: error)
                return false
            }
            guard allowReconnect, shouldRecoverFromTransportError(error) else {
                errorMessage = error.localizedDescription
                return false
            }

            await reconnect(refreshSummaries: false, debugTrigger: "session refresh recovery")

            do {
                if let snapshot = try await connection.subscribe(resource: uri) {
                    applySnapshot(snapshot, as: .session)
                }
                sessionDebugStatus.lastSessionRefreshAt = now()
                sessionDebugStatus.lastSessionRefreshURI = uri
                sessionsRequiringAuth.remove(uri)
                authRequiredResources.removeValue(forKey: uri)
                errorMessage = nil
                return true
            } catch {
                if isAuthRequiredError(error) {
                    markAuthRequired(uri: uri, error: error)
                    return false
                }
                errorMessage = error.localizedDescription
                return false
            }
        }
    }

    private func shouldRecoverFromTransportError(_ error: Error) -> Bool {
        if let connectionError = error as? AHPConnection.ConnectionError {
            switch connectionError {
            case .requestFailed:
                return false
            default:
                return true
            }
        }
        return true
    }

    /// True when `error` is a JSON-RPC `AuthRequired` (-32007) response — i.e.
    /// the agent itself is rejecting the request because the user hasn't
    /// authenticated, not because the connection is broken.
    func isAuthRequiredError(_ error: Error) -> Bool {
        guard let connectionError = error as? AHPConnection.ConnectionError else { return false }
        switch connectionError {
        case .authRequired:
            return true
        case .requestFailed(let code, _) where code == AhpErrorCodes.authRequired:
            return true
        default:
            return false
        }
    }

    /// Extract resources from an `AuthRequired` `ConnectionError`, if any.
    private func authResources(from error: Error) -> [ProtectedResourceMetadata] {
        if case .authRequired(_, let resources) = error as? AHPConnection.ConnectionError {
            return resources
        }
        return []
    }

    /// Record an auth-required failure for `uri`, capturing any resources the
    /// server provided so the inline panel can drive the OAuth flow.
    private func markAuthRequired(uri: String, error: Error) {
        sessionsRequiringAuth.insert(uri)
        let resources = authResources(from: error)
        if !resources.isEmpty {
            authRequiredResources[uri] = resources
        }
    }

    /// Resources advertised for the currently selected session's auth requirement.
    var currentAuthRequiredResources: [ProtectedResourceMetadata] {
        guard let uri = selectedSessionURI else { return [] }
        return authRequiredResources[uri] ?? []
    }

    /// Push a bearer token for every resource the agent declared as protected,
    /// then re-subscribe to the affected session. Returns `true` on success.
    @discardableResult
    func authenticateCurrentSession(token: String) async -> Bool {
        guard let uri = selectedSessionURI else { return false }
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            errorMessage = "Token cannot be empty."
            return false
        }
        let resources = authRequiredResources[uri] ?? []
        guard !resources.isEmpty else {
            errorMessage = "No authentication target advertised by the server."
            return false
        }
        authenticatingSessions.insert(uri)
        defer { authenticatingSessions.remove(uri) }
        do {
            for resource in resources {
                try await connection.authenticate(channel: uri, resource: resource.resource, token: trimmed)
            }
        } catch {
            errorMessage = "Sign in failed: \(error.localizedDescription)"
            return false
        }
        sessionsRequiringAuth.remove(uri)
        authRequiredResources.removeValue(forKey: uri)
        await selectSession(uri: uri, debugTrigger: "retry after authenticate")
        return true
    }

    /// Forward the user's saved GitHub token to every protected resource the
    /// currently-known agents advertised. Mirrors vscode-dev's behaviour of
    /// pushing the same token used for the tunnel/Dev Tunnels API to the AHP
    /// host via the `authenticate` command right after `initialize`, so
    /// `AuthRequired` (-32007) never fires in normal use.
    ///
    /// Best-effort: per-resource failures are recorded in
    /// `sessionDebugStatus.lastAutoAuthError` but do not surface as a modal —
    /// if a token is wrong the agent will reject a later request with
    /// `AuthRequired`, at which point the inline panel takes over.
    private func pushTokenToProtectedResources() async {
        guard let token = TunnelTokenStore.load(), !token.isEmpty else { return }

        var unique = Set<String>()
        var resources: [String] = []
        for agent in rootState.agents {
            for meta in agent.protectedResources ?? [] {
                if unique.insert(meta.resource).inserted {
                    resources.append(meta.resource)
                }
            }
        }
        guard !resources.isEmpty else { return }

        for resource in resources {
            do {
                try await connection.authenticate(channel: RootResourceURI, resource: resource, token: token)
            } catch {
                sessionDebugStatus.lastAutoAuthError =
                    "authenticate(\(resource)) failed: \(error.localizedDescription)"
            }
        }
    }

    /// True if the currently selected session is blocked on agent authentication.
    var currentSessionRequiresAuth: Bool {
        guard let uri = selectedSessionURI else { return false }
        return sessionsRequiringAuth.contains(uri)
    }

    /// Ensure we are subscribed to a terminal URI (no-op if already subscribed or
    /// a subscribe is in flight). Safe to call repeatedly from view `.task` handlers.
    func ensureTerminalSubscribed(uri: String) async {
        if terminals[uri] != nil { return }
        if subscribingTerminals.contains(uri) { return }
        subscribingTerminals.insert(uri)
        defer { subscribingTerminals.remove(uri) }
        do {
            if let snapshot = try await connection.subscribe(resource: uri) {
                applySnapshot(snapshot, as: .terminal)
            }
        } catch {
            print("[AHP] Terminal subscribe failed for \(uri): \(error)")
        }
    }

    /// Create a new interactive terminal, subscribe to it, and return its URI.
    @discardableResult
    func createTerminal(name: String = "Terminal", cols: Int = 80, rows: Int = 24) async -> String? {
        let terminalId = UUID().uuidString
        let uri = "terminal:/\(terminalId)"
        do {
            try await connection.createTerminal(params: CreateTerminalParams(
                channel: uri,
                claim: .client(TerminalClientClaim(kind: .client, clientId: connection.clientId)),
                name: name,
                cols: cols,
                rows: rows
            ))
            await ensureTerminalSubscribed(uri: uri)
            return uri
        } catch {
            errorMessage = "Failed to create terminal: \(error.localizedDescription)"
            return nil
        }
    }

    /// Dispose a terminal and remove local state.
    func disposeTerminal(uri: String) async {
        do {
            try await connection.disposeTerminal(terminal: uri)
        } catch {
            print("[AHP] Terminal dispose failed: \(error)")
        }
        terminals.removeValue(forKey: uri)
    }

    // MARK: - Terminal Actions

    /// Dispatch user input to a terminal (side-effect-only — reducer is a no-op).
    func dispatchTerminalInput(terminal: String, data: String) async {
        let action = StateAction.terminalInput(TerminalInputAction(
            type: .terminalInput,
            data: data
        ))
        do {
            try await connection.dispatchAction(action, channel: terminal)
        } catch {
            print("[AHP] Terminal input dispatch failed: \(error)")
        }
    }

    /// Dispatch a terminal resize event.
    func dispatchTerminalResize(terminal: String, cols: Int, rows: Int) async {
        let action = StateAction.terminalResized(TerminalResizedAction(
            type: .terminalResized,
            cols: cols,
            rows: rows
        ))
        // Apply locally
        if let state = terminals[terminal] {
            terminals[terminal] = terminalReducer(state: state, action: action)
        }
        do {
            try await connection.dispatchAction(action, channel: terminal)
        } catch {
            print("[AHP] Terminal resize dispatch failed: \(error)")
        }
    }
}

// MARK: - Changes

extension AppStore {
    /// The changesets of the open chat, then its session's.
    var currentChangesets: [Changeset] {
        ChangesetCatalogue.openable(chat: currentChat?.changesets, session: currentSession?.changesets)
    }

    /// Subscribe to a changeset while a view shows it; the state arrives in
    /// ``changesets``. Pair with ``closeChangeset(uri:)``. Subscribing again
    /// after a reconnect is harmless and picks up what was missed.
    func openChangeset(uri: String) async throws {
        openChangesets.insert(uri)
        guard let snapshot = try await connection.subscribe(resource: uri) else { return }
        // The view may have gone while we waited.
        guard openChangesets.contains(uri) else {
            try? await connection.unsubscribe(resource: uri)
            return
        }
        applySnapshot(snapshot, as: .changeset)
    }

    func closeChangeset(uri: String) async {
        openChangesets.remove(uri)
        guard changesets.removeValue(forKey: uri) != nil else { return }
        try? await connection.unsubscribe(resource: uri)
    }

    /// Read both versions of `file` and compare them. Throws if either cannot
    /// be read: a missing version must never look like an empty file.
    func diff(of file: EditedFile) async throws -> FileDiff {
        var before: Data?
        var after: Data?
        if let uri = file.beforeContent { before = try await readFile(uri).data }
        if let uri = file.afterContent { after = try await readFile(uri).data }
        let change = file.change
        return await Task.detached { [before, after] in
            FileDiff.make(change: change, before: before, after: after)
        }.value
    }
}

/// One entry of a host folder listing.
struct FolderEntry: Hashable {
    let name: String
    let isDirectory: Bool

    /// Dot-files and dot-folders, hidden unless asked for.
    var isHidden: Bool { name.hasPrefix(".") }
}

/// A file read from the host.
struct HostFile {
    let uri: String
    let data: Data
    let contentType: String?

    var text: String? { String(data: data, encoding: .utf8) }
    var isMarkdown: Bool {
        contentType == "text/markdown" || ["md", "markdown"].contains(FolderURI.name(uri).split(separator: ".").last?.lowercased() ?? "")
    }
}

// MARK: - Session sharing

extension AppStore {
    /// Ask the host whether `uri` is ours and with whom it is shared. A
    /// failure other than the two the extension defines leaves what we knew.
    func refreshSharing(for uri: String) async {
        guard connectionState == .connected else { return }
        do {
            sessionSharing[uri] = try await connection.sessionSharing(session: uri)
        } catch {
            print("[AHP] sessionGrants failed for \(uri): \(error)")
        }
    }

    /// Share `uri` with `grantee` at `level`, or stop sharing with `nil`, then
    /// re-read the grants. Returns the error to show, if any.
    @discardableResult
    func share(_ uri: String, with grantee: SessionGrantee, level: SessionShareLevel?) async -> String? {
        do {
            try await connection.shareSession(session: uri, grantee: grantee, level: level)
            await refreshSharing(for: uri)
            return nil
        } catch {
            return error.localizedDescription
        }
    }
}

