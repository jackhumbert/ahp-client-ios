import AgentHostProtocol
import PhotosUI
import SwiftUI
import UIKit

/// Main chat view showing the conversation with the agent.
struct ChatView: View {
    @Environment(AppStore.self) private var store
    @AppStorage("showSessionDebugStatus") private var showSessionDebugStatus = false
    @State private var inputText = ""
    /// Images picked or pasted into the message box, sent with the next message.
    @State private var inputImages: [ComposerImage] = []
    @State private var inputFocused = false
    /// `/` and `@` suggestions for the message being typed.
    @State private var completer = MessageCompleter()
    /// Tracks whether the scroll position is at (or near) the bottom.
    @State private var isAtBottom = true
    /// URI of an interactive terminal to navigate to.
    @State private var activeTerminalURI: String?
    @State private var browsingFiles = false
    @State private var showingChanges = false
    @State private var sharing = false
    @State private var scheduling = false
    @State private var summarizing = false
    @State private var renaming = false
    @State private var confirmingArchive = false
    @Environment(\.dismiss) private var dismiss
    /// A file a link in a reply points at, open in a sheet.
    @State private var openedFile: FileLink?
    /// Currently presented input request in the modal sheet.
    @State private var presentedInputRequestId: String?

    // MARK: - Scroll helpers

    /// The stable ID of the bottom-sentinel view used as the scroll target.
    private let bottomID = "chat-bottom-sentinel"
    private var sessionPermissionPickerModel: SessionPermissionPickerModel? {
        guard let session = store.currentSession else { return nil }
        return SessionPermissionPickerModel(session: session, chatValues: currentChatConfigValues)
    }
    private var sessionEffortPickerModel: SessionPermissionPickerModel? {
        guard let session = store.currentSession else { return nil }
        return SessionPermissionPickerModel(effortOf: session, chatValues: currentChatConfigValues)
    }
    /// The current chat's own config values, which win over the session's.
    private var currentChatConfigValues: [String: AnyCodable]? {
        store.currentChatURI.flatMap { store.chats[$0]?.config?.values }
    }
    private var sessionModelPickerModel: SessionModelPickerModel? {
        guard let session = store.currentSession else { return nil }
        let selectedModelId = store.selectedSessionURI.flatMap { store.selectedModelId(for: $0) }
        return SessionModelPickerModel(session: session, agents: store.agents, selectedModelId: selectedModelId)
    }

    /// False only when the model chosen for this session says it cannot see.
    private var acceptsImages: Bool {
        guard let session = store.currentSession else { return true }
        return ComposerImage.accepted(
            byModel: store.selectedSessionURI.flatMap { store.selectedModelId(for: $0) },
            provider: session.provider,
            agents: store.agents
        )
    }

    /// What started the open session, when another session delegated it.
    private var delegationOrigin: DelegationOrigin? {
        store.selectedSessionURI
            .flatMap { uri in store.sessionSummaries.first { $0.resource == uri } }
            .flatMap { DelegationOrigin($0.origin) }
    }

    /// True when the active turn has at least one streaming or running tool
    /// call. Used to suppress the floating input-request prompt because the
    /// owning tool card already shows its own "Respond" CTA.
    private var hasInProgressToolCall: Bool {
        guard let parts = store.currentChat?.activeTurn?.responseParts else { return false }
        for part in parts {
            if case .toolCall(let tc) = part {
                switch tc.toolCall {
                case .streaming, .running: return true
                default: continue
                }
            }
        }
        return false
    }

    private func scrollToBottom(_ proxy: ScrollViewProxy, animated: Bool) {
        if animated {
            withAnimation(.easeOut(duration: 0.2)) {
                proxy.scrollTo(bottomID, anchor: .bottom)
            }
        } else {
            proxy.scrollTo(bottomID, anchor: .bottom)
        }
    }

    var body: some View {
        ScrollViewReader { proxy in
            ZStack(alignment: .bottomTrailing) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        if store.currentSessionRequiresAuth {
                            AuthRequiredPanel(session: store.currentSession)
                                .padding(.top, 24)
                        }

                        if let origin = delegationOrigin {
                            DelegationOriginLink(origin: origin)
                        }

                        if let chat = store.currentChat {
                            // Completed turns
                            ForEach(chat.turns, id: \.id) { turn in
                                TurnView(turn: turn, activeTurnId: nil)
                                    .id(turn.id)
                            }

                            // Active turn (streaming)
                            if let activeTurn = chat.activeTurn {
                                ActiveTurnView(turn: activeTurn)
                                    .id("active-\(activeTurn.id)")
                            }

                            // Messages waiting to be sent: a steering one
                            // joins the turn in flight at the host's next
                            // opportunity, a queued one starts a turn after it
                            // (or at once when the chat is idle).
                            ForEach(chat.pendingMessages, id: \.id) { msg in
                                let steering = msg.kind == .steering
                                PendingMessageView(
                                    message: msg,
                                    caption: steering ? "Next — joins this turn" : "Later — after this turn",
                                    captionIcon: steering ? "arrow.turn.down.right" : "clock",
                                    onRemove: {
                                        Task { await store.removePendingMessage(kind: msg.kind ?? .queued, id: msg.id) }
                                    }
                                )
                                .id("pending-\(msg.id)")
                            }
                        }

                        // Bottom sentinel — scroll target and at-bottom detection.
                        Color.clear
                            .frame(height: 1)
                            .id(bottomID)
                            .onAppear  { isAtBottom = true }
                            .onDisappear { isAtBottom = false }
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, 8)
                    .padding(.bottom, 8)
                }
                .defaultScrollAnchor(.bottom)
                .onAppear {
                    isAtBottom = true
                    scrollToBottom(proxy, animated: false)
                }
                .onChange(of: store.selectedSessionURI) {
                    isAtBottom = true
                    scrollToBottom(proxy, animated: false)
                }
                .onChange(of: store.currentChatURI) {
                    isAtBottom = true
                    scrollToBottom(proxy, animated: false)
                }
                .onChange(of: store.currentChat?.activeTurn?.responseParts.count) {
                    if isAtBottom {
                        scrollToBottom(proxy, animated: true)
                    }
                }
                .onChange(of: store.currentChat?.turns.count) {
                    if isAtBottom {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                            scrollToBottom(proxy, animated: true)
                        }
                    }
                }
                .onChange(of: store.currentChat?.pendingMessages.map(\.id)) {
                    if isAtBottom {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
                            scrollToBottom(proxy, animated: true)
                        }
                    }
                }

                // Scroll-to-bottom button — visible when the user has scrolled up.
                if !isAtBottom {
                    Button {
                        scrollToBottom(proxy, animated: true)
                    } label: {
                        if #available(iOS 26, *) {
                            Image(systemName: "arrow.down")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(.primary)
                                .padding(12)
                                .glassEffect(.regular.interactive(), in: .circle)
                        } else {
                            Image(systemName: "arrow.down")
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(.primary)
                                .padding(10)
                                .background(.ultraThinMaterial, in: Circle())
                        }
                    }
                    .padding(.trailing, 16)
                    .padding(.bottom, 16)
                    .accessibilityLabel("Scroll to bottom")
                    .transition(.scale.combined(with: .opacity))
                    .animation(.easeOut(duration: 0.15), value: isAtBottom)
                }
            }
            .overlay(alignment: .top) {
                VStack(spacing: 8) {
                    if store.isCurrentSessionStale || store.isCurrentSessionSyncing {
                        SessionSyncStatusBar(isSyncing: store.isCurrentSessionSyncing)
                            .transition(.move(edge: .top).combined(with: .opacity))
                    }

                    // Floating reconnect progress bar
                    if store.isReconnectBannerVisible {
                        ReconnectProgressBar(
                            stage: store.connectionStage,
                            serverName: store.selectedServer?.name
                        )
                            .transition(.move(edge: .top).combined(with: .opacity))
                    }
                }
                .padding(.top, 8)
            }
            .animation(.easeInOut(duration: 0.2), value: store.isReconnectBannerVisible)
            .animation(.easeInOut(duration: 0.25), value: store.isCurrentSessionStale)
            .animation(.easeInOut(duration: 0.25), value: store.isCurrentSessionSyncing)
            // InputBar is declared as a safe-area inset so the scroll view
            // shrinks its visible frame to end above the bar. This ensures
            // scrollToBottom lands at the true visible bottom, not behind the bar.
            .safeAreaInset(edge: .bottom, spacing: 0) {
                VStack(spacing: 8) {
                    if let work = store.currentChat?.backgroundWork, !work.isEmpty {
                        BackgroundWorkBar(work: work) { uri in
                            activeTerminalURI = uri
                        }
                    }

                    // Pending input requests (elicitation) — shown only when
                    // no in-progress tool call owns the request. The active
                    // tool card embeds its own "Respond" CTA in that case.
                    let requests = store.currentInputRequests
                    if !requests.isEmpty,
                       !hasInProgressToolCall {
                        VStack(spacing: 8) {
                            ForEach(requests, id: \.id) { request in
                                InputRequestPrompt(request: request) {
                                    presentedInputRequestId = request.id
                                }
                            }
                        }
                        .padding(.horizontal, 14)
                    }


                    if showSessionDebugStatus {
                        SessionDebugStatusBar(
                            connectionState: store.connectionState,
                            isSessionSyncing: store.isCurrentSessionSyncing,
                            isSessionStale: store.isCurrentSessionStale,
                            selectedSessionURI: store.selectedSessionURI,
                            status: store.sessionDebugStatus
                        )
                    }

                    if store.isCurrentChatReadOnly {
                        ReadOnlyChatBar()
                    } else if store.isCurrentChatSteerOnly && store.currentChat?.activeTurn == nil {
                        ReadOnlyChatBar(caption: "Messages can join this chat's turn while it runs")
                    } else {
                        InputBar(
                            text: $inputText,
                            isFocused: $inputFocused,
                            images: $inputImages,
                            completer: completer,
                            acceptsImages: acceptsImages,
                            modelPicker: SessionInlineAccessories(
                                permissionModel: sessionPermissionPickerModel,
                                effortModel: sessionEffortPickerModel,
                                modelPickerModel: sessionModelPickerModel
                            ),
                            // A steer-only chat takes messages that join its turn, nothing else.
                            deliveries: store.isCurrentChatSteerOnly ? [.next] : AppStore.Delivery.allCases
                        ) { delivery in
                            // Images alone are a message too.
                            let images = acceptsImages ? inputImages : []
                            guard !inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                    || !images.isEmpty else { return }
                            let message = inputText
                            let attachments = completer.take(for: message) + ComposerImage.attachments(images)
                            inputText = ""
                            inputImages = []
                            Task {
                                await store.sendMessage(
                                    message,
                                    attachments: attachments.isEmpty ? nil : attachments,
                                    delivery: delivery
                                )
                            }
                        }
                    }
                }
            }
        }
        .navigationTitle(chatTitle)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .principal) {
                ChatTitleMenu(sessionTitle: chatTitle)
            }
            ToolbarItem(placement: .navigationBarTrailing) {
                Menu {
                    if store.currentWorkingDirectory != nil {
                        Button("Browse Files", systemImage: "folder") {
                            browsingFiles = true
                        }
                        .disabled(store.connectionState != .connected)
                    }
                    if !store.currentChangesets.isEmpty {
                        Button("Changes", systemImage: "plus.forwardslash.minus") {
                            showingChanges = true
                        }
                        .disabled(store.connectionState != .connected)
                    }
                    Button("New Terminal", systemImage: "terminal") {
                        Task {
                            if let uri = await store.createTerminal() {
                                activeTerminalURI = uri
                            }
                        }
                    }
                    .disabled(store.connectionState != .connected)
                    if store.summaryModel != nil, !(store.currentChat?.turns.isEmpty ?? true) {
                        Button("Summarize", systemImage: "text.append") {
                            summarizing = true
                        }
                        .disabled(store.connectionState != .connected)
                    }
                    switch sharingState {
                    case .owner(let grants)?:
                        Button(grants.isEmpty ? "Share…" : "Shared with \(grants.count)…",
                               systemImage: grants.isEmpty ? "person.badge.plus" : "person.2") {
                            sharing = true
                        }
                        .disabled(store.connectionState != .connected)
                    case .sharedWithYou?:
                        Label("Shared with you", systemImage: "person.2")
                    default:
                        EmptyView()
                    }
                    if store.automationCapabilities?.create != nil,
                       store.automationCapabilities?.oneTime != nil,
                       store.automationCapabilities?.targets?.chat != nil,
                       !store.isCurrentChatReadOnly {
                        Button("Send Later…", systemImage: "clock") {
                            scheduling = true
                        }
                        .disabled(store.connectionState != .connected)
                    }
                    if let summary = currentSummary {
                        let isArchived = summary.status.contains(.isArchived)
                        Button("Rename…", systemImage: "pencil") { renaming = true }
                            .disabled(store.connectionState != .connected)
                        Button(isArchived ? "Unarchive" : "Archive",
                               systemImage: isArchived ? "tray.and.arrow.up" : "archivebox") {
                            if isArchived {
                                Task { await store.setArchived(false, uri: summary.resource) }
                            } else if summary.status.isWorking {
                                confirmingArchive = true
                            } else {
                                archive(summary.resource)
                            }
                        }
                        .disabled(store.connectionState != .connected)
                    }
                    Button("Reconnect", systemImage: "arrow.trianglehead.2.clockwise") {
                        Task { await store.reconnect() }
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .accessibilityLabel("Chat actions")
                }
            }
        }
        .navigationDestination(item: $activeTerminalURI) { uri in
            InteractiveTerminalView(terminalURI: uri)
        }
        // Links in replies: web links open in the browser, anything naming a
        // file resolves against the session's folder and opens here.
        .environment(\.openURL, OpenURLAction { url in
            guard let link = FileLink.resolve(url.absoluteString, base: store.currentWorkingDirectory) else {
                return .systemAction
            }
            openedFile = link
            return .handled
        })
        // Reply on selected text quotes it into the message box.
        .environment(\.quoteReply) { selection in
            inputText = QuoteReply.draft(inputText, quoting: selection)
            inputFocused = true
        }
        .renameSession(currentSummary, isPresented: $renaming)
        .confirmArchiving(isPresented: $confirmingArchive) {
            if let uri = store.selectedSessionURI { archive(uri) }
        }
        .sheet(isPresented: $summarizing) {
            ChatSummaryView()
                .environment(store)
        }
        .sheet(isPresented: $scheduling) {
            if let session = store.selectedSessionURI, let chat = store.currentChatURI {
                AutomationEditorView(chat: (session: session, chat: chat), initialTitle: "Later in \(chatTitle)")
                    .environment(store)
            }
        }
        .sheet(isPresented: $sharing) {
            if let uri = store.selectedSessionURI {
                ShareSessionView(sessionURI: uri)
                    .environment(store)
            }
        }
        // Whether this session is ours to share, or shared with us (asked
        // once per session and connection; hosts without sharing say no).
        .task(id: SharingProbe(session: store.selectedSessionURI, connected: store.connectionState == .connected)) {
            if let uri = store.selectedSessionURI, store.sessionSharing[uri] == nil {
                await store.refreshSharing(for: uri)
            }
        }
        .sheet(isPresented: $showingChanges) {
            ChangesView(changesets: store.currentChangesets)
                .environment(store)
        }
        .sheet(isPresented: $browsingFiles) {
            if let folder = store.currentWorkingDirectory {
                FolderBrowserView(start: folder)
                    .environment(store)
            }
        }
        .sheet(item: $openedFile) { link in
            NavigationStack {
                FileViewerView(link: link)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Done") { openedFile = nil }
                        }
                    }
            }
            .environment(store)
        }
        .sheet(item: Binding(
            get: { presentedInputRequest.map { IdentifiedRequest(request: $0) } },
            set: { presentedInputRequestId = $0?.request.id }
        )) { wrapper in
            InputRequestSheet(request: wrapper.request) {
                presentedInputRequestId = nil
            }
        }
        .onChange(of: store.currentInputRequests.map(\.id)) { _, ids in
            // Auto-dismiss the sheet if the active request was resolved.
            if let id = presentedInputRequestId, !ids.contains(id) {
                presentedInputRequestId = nil
            }
        }
    }

    private var sharingState: SessionSharing? {
        store.selectedSessionURI.flatMap { store.sessionSharing[$0] }
    }

    private var currentSummary: SessionSummary? {
        store.sessionSummaries.first { $0.resource == store.selectedSessionURI }
    }

    /// Files the session away and goes back to the list.
    private func archive(_ uri: String) {
        Task { await store.setArchived(true, uri: uri) }
        dismiss()
    }

    private var chatTitle: String {
        store.currentSession?.title.isEmpty == false ? store.currentSession!.title : "New Chat"
    }

    /// The full request currently presented in the modal sheet, if any.
    private var presentedInputRequest: ChatInputRequest? {
        guard let id = presentedInputRequestId else { return nil }
        return store.currentInputRequests.first(where: { $0.id == id })
    }
}

private struct SharingProbe: Equatable {
    var session: String?
    var connected: Bool
}

/// Wrapper to make `ChatInputRequest` `Identifiable` for `.sheet(item:)`.
private struct IdentifiedRequest: Identifiable {
    let request: ChatInputRequest
    var id: String { request.id }
}

// MARK: - SessionSyncStatusBar

private struct SessionSyncStatusBar: View {
    let isSyncing: Bool

    var body: some View {
        HStack(spacing: 8) {
            if isSyncing {
                ProgressView()
                    .controlSize(.small)
            } else {
                Image(systemName: "clock.arrow.trianglehead.counterclockwise.rotate.90")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
            }

            Text(isSyncing ? "Syncing session…" : "Session content may be stale")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial, in: Capsule())
        .shadow(color: .black.opacity(0.08), radius: 4, y: 2)
    }
}

private struct SessionDebugStatusBar: View {
    let connectionState: AHPConnection.ConnectionState
    let isSessionSyncing: Bool
    let isSessionStale: Bool
    let selectedSessionURI: String?
    let status: SessionDebugStatus

    var body: some View {
        Button(action: copyDebugDetails) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Circle()
                        .fill(connectionColor)
                        .frame(width: 7, height: 7)

                    Text("state \(connectionLabel)")
                        .fontWeight(.semibold)

                    Text("session \(sessionLabel)")
                        .foregroundStyle(.secondary)
                }

                Text(triggerLine)
                    .foregroundStyle(.secondary)

                Text(pathLine)
                    .foregroundStyle(.secondary)

                Text(timingLine)
                    .foregroundStyle(.secondary)
            }
            .font(.caption2.monospacedDigit())
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(Color(.systemGray4), lineWidth: 0.5)
            )
            .padding(.horizontal, 12)
        }
        .buttonStyle(.plain)
        .accessibilityHint("Copies detailed session debug information")
    }

    private var connectionColor: Color {
        switch connectionState {
        case .connected: Color(.systemGreen)
        case .connecting, .reconnecting: .orange
        case .disconnected: .red
        }
    }

    private var connectionLabel: String {
        switch connectionState {
        case .connected: "connected"
        case .connecting: "connecting"
        case .reconnecting: "reconnecting"
        case .disconnected: "disconnected"
        }
    }

    private var sessionLabel: String {
        if isSessionSyncing { return "syncing" }
        if isSessionStale { return "stale" }
        return "ready"
    }

    private var triggerLine: String {
        let trigger = status.lastTrigger ?? "none"
        let detail = status.lastTriggerDetail.map { " (\($0))" } ?? ""
        return "trigger \(trigger)\(detail) · \(ageText(status.lastTriggerAt))"
    }

    private var pathLine: String {
        let labels = collapsedPathLabels
        guard !labels.isEmpty else { return "path none" }
        return "path " + labels.joined(separator: " -> ")
    }

    private var collapsedPathLabels: [String] {
        let labels = status.recentEvents.suffix(4).map(\.label)
        var collapsed: [String] = []
        for label in labels where collapsed.last != label {
            collapsed.append(label)
        }
        return collapsed
    }

    private var timingLine: String {
        let summaries = "summaries \(ageText(status.lastSessionSummariesFetchAt))"
        let session = status.lastSessionRefreshAt.map { _ in
            "session \(ageText(status.lastSessionRefreshAt))"
        } ?? "session never"
        let reconnect = "reconnect \(ageText(status.lastSuccessfulReconnectAt))"
        let state = "state \(ageText(status.lastConnectionStateChangeAt))"
        return "\(summaries) · \(session) · \(reconnect) · \(state)"
    }

    private var copyText: String {
        """
        state: \(connectionLabel)
        session: \(sessionLabel)
        selectedSessionURI: \(selectedSessionURI ?? "none")
        lastTrigger: \(status.lastTrigger ?? "none")
        lastTriggerDetail: \(status.lastTriggerDetail ?? "none")
        recentPath: \(status.recentEvents.map(\.label).joined(separator: " -> "))
        lastTriggerAt: \(copyDate(status.lastTriggerAt))
        lastConnectionStateChangeAt: \(copyDate(status.lastConnectionStateChangeAt))
        lastSuccessfulConnectAt: \(copyDate(status.lastSuccessfulConnectAt))
        lastSuccessfulReconnectAt: \(copyDate(status.lastSuccessfulReconnectAt))
        lastSessionSummariesFetchAt: \(copyDate(status.lastSessionSummariesFetchAt))
        lastSessionRefreshAt: \(copyDate(status.lastSessionRefreshAt))
        lastSessionRefreshURI: \(status.lastSessionRefreshURI ?? "none")
        """
    }

    private func copyDebugDetails() {
        UIPasteboard.general.string = copyText
        UINotificationFeedbackGenerator().notificationOccurred(.success)
    }

    private func ageText(_ date: Date?) -> String {
        guard let date else { return "never" }
        let seconds = max(0, Int(Date().timeIntervalSince(date)))
        if seconds < 60 { return "\(seconds)s" }
        let minutes = seconds / 60
        if minutes < 60 { return "\(minutes)m" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours)h" }
        return "\(hours / 24)d"
    }

    private func copyDate(_ date: Date?) -> String {
        guard let date else { return "never" }
        return date.ISO8601Format()
    }
}

// MARK: - InputBar

extension InputBar where ModelPicker == EmptyView {
    init(text: Binding<String>, isFocused: Binding<Bool>, onSubmit: @escaping () -> Void) {
        self.init(text: text, isFocused: isFocused, images: .constant([]), modelPicker: nil) { _ in onSubmit() }
    }
}

struct InputBar<ModelPicker: View>: View {
    @Binding var text: String
    @Binding var isFocused: Bool
    /// Images to send with the message, picked from Photos or pasted.
    @Binding var images: [ComposerImage]
    /// Holds the suggestions shown above the box.
    var completer = MessageCompleter()
    /// False hides the picture button and leaves Paste to text.
    var acceptsImages = true
    /// Sits in the box's bottom-left corner, across from Send.
    var modelPicker: ModelPicker?
    /// The deliveries the menu offers while a turn runs.
    var deliveries: [AppStore.Delivery] = AppStore.Delivery.allCases
    /// How to deliver it only matters while a turn is running.
    let onSubmit: (AppStore.Delivery) -> Void

    @Environment(AppStore.self) private var store
    @State private var pickedPhotos: [PhotosPickerItem] = []

    private var isStreaming: Bool {
        store.currentChat?.activeTurn != nil
    }

    private var canSend: Bool {
        !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || (acceptsImages && !images.isEmpty)
    }

    private let containerRadius: CGFloat = 20

    /// The suggestions that belong to what is in the box right now.
    private var suggestions: [CompletionItem] {
        isFocused && completer.typed.text == text ? completer.items : []
    }

    var body: some View {
        VStack(spacing: 8) {
            if !suggestions.isEmpty {
                CompletionList(items: suggestions) { item in
                    if let message = completer.accept(item) { text = message.text }
                }
            }
            messageBox
        }
        .task(id: Asking(typed: completer.typed, chat: store.currentChatURI)) {
            await completer.refresh(triggers: store.completionTriggers) { message in
                await store.completions(for: message)
            }
        }
    }

    private struct Asking: Equatable {
        let typed: TypedMessage
        let chat: String?
    }

    private var messageBox: some View {
        VStack(spacing: 0) {
            if acceptsImages, !images.isEmpty {
                ComposerImageStrip(images: $images)
            }

            // Text field row. Paste takes images as well as text.
            ComposerTextView(
                text: $text,
                isFocused: $isFocused,
                typed: Bindable(completer).typed,
                onPasteImages: acceptsImages ? { attach($0) } : nil
            )
            .overlay(alignment: .topLeading) {
                if text.isEmpty {
                    Text("Message the agent…")
                        .font(.body)
                        .foregroundStyle(Color(.placeholderText))
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)
            .padding(.bottom, 8)

            // Toolbar row
            HStack(spacing: 12) {
                if acceptsImages {
                    PhotosPicker(selection: $pickedPhotos, maxSelectionCount: 6, matching: .images) {
                        Image(systemName: "photo")
                            .font(.system(size: 16))
                            .foregroundStyle(.secondary)
                            .frame(width: 28, height: 32)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Attach photos")
                }
                if let modelPicker {
                    modelPicker
                }
                Spacer(minLength: 0)

                if isStreaming {
                    // While the agent works: Stop, and — once there is
                    // something typed — Send, which steers by default (Next)
                    // and offers Now / Later on a long press.
                    if canSend {
                        Menu {
                            ForEach(deliveries) { delivery in
                                Button {
                                    submit(delivery)
                                } label: {
                                    Label(delivery.title, systemImage: delivery.systemImage)
                                    Text(delivery.detail)
                                }
                            }
                        } label: {
                            circle(systemImage: "arrow.up", fill: .black, foreground: .white)
                        } primaryAction: {
                            submit(.next)
                        }
                        .accessibilityLabel("Send")
                        .accessibilityHint(deliveries.count > 1 ? "Joins the current turn. Hold for Now or Later." : "Joins the current turn.")
                    }
                    Button {
                        Task { await store.cancelTurn() }
                    } label: {
                        circle(systemImage: "stop.fill", fill: Color(.systemGray5), foreground: .primary, ring: true)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Stop turn")
                } else {
                    Button {
                        submit(.next)
                    } label: {
                        circle(
                            systemImage: "arrow.up",
                            fill: canSend ? .black : Color(.systemGray3),
                            foreground: .white
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(!canSend)
                    .accessibilityLabel("Send message")
                }
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 10)
        }
        .glassInputBackground(cornerRadius: containerRadius)
        .padding(.horizontal, 12)
        .padding(.bottom, 6)
        .onChange(of: pickedPhotos) { _, picked in
            guard !picked.isEmpty else { return }
            pickedPhotos = []
            Task {
                var loaded: [UIImage] = []
                for item in picked {
                    if let data = try? await item.loadTransferable(type: Data.self),
                       let image = UIImage(data: data) {
                        loaded.append(image)
                    }
                }
                attach(loaded)
            }
        }
    }

    private func submit(_ delivery: AppStore.Delivery) {
        isFocused = false
        onSubmit(delivery)
    }

    /// Encodes off the main thread — a full-size photo takes a moment — and
    /// adds what encoded, in order.
    private func attach(_ picked: [UIImage]) {
        guard !picked.isEmpty else { return }
        Task {
            let encoded = await Task.detached { picked.compactMap { ComposerImage($0) } }.value
            images.append(contentsOf: encoded)
        }
    }

    private func circle(systemImage: String, fill: Color, foreground: Color, ring: Bool = false) -> some View {
        Image(systemName: systemImage)
            .font(.system(size: 14, weight: .bold))
            .foregroundStyle(foreground)
            .frame(width: 32, height: 32)
            .background(Circle().fill(fill))
            .overlay(Circle().stroke(Color(.systemGray3), lineWidth: ring ? 1 : 0))
    }
}

extension AppStore.Delivery {
    var title: String {
        switch self {
        case .now: "Now"
        case .next: "Next"
        case .later: "Later"
        }
    }

    var detail: String {
        switch self {
        case .now: "Stop and send this instead"
        case .next: "Join the current turn"
        case .later: "Send when this turn ends"
        }
    }

    var systemImage: String {
        switch self {
        case .now: "bolt"
        case .next: "arrow.turn.down.right"
        case .later: "clock"
        }
    }
}

// MARK: - Session Permission Picker

/// Session config properties that mean "how are tool calls approved", with the
/// values that identify each. A property is only treated as a permission
/// setting when every value it offers is one of these, so a host's unrelated
/// property that happens to share a name is left alone.
///
/// - `autoApprove`: VS Code / Copilot's setting.
/// - `permissionMode`: Claude Code's own modes, which `ahp-host-claude`
///   exposes under Claude Code's names (Ask, Accept edits, Auto, Plan).
private let permissionConfigKeys: [(key: String, values: Set<String>)] = [
    ("autoApprove", ["default", "autoApprove", "autopilot"]),
    ("permissionMode", ["default", "acceptEdits", "auto", "plan", "bypassPermissions"]),
]

private struct SessionPermissionOption: Identifiable {
    let value: String
    let label: String

    var id: String { value }
}

private struct SessionModelOption: Identifiable {
    let id: String
    let label: String
}

private struct SessionPermissionPickerModel {
    /// The config property this picker reads and writes.
    let key: String
    let title: String
    let options: [SessionPermissionOption]
    let selectedValue: String
    /// False when the host fixes the setting for the session's life (not
    /// chat- or session-mutable, or `readOnly`): the current mode is shown, not offered.
    let isMutable: Bool
    /// The icon beside the shown value.
    var systemImage = "lock.shield"
    /// "This chat" when the shown value is the chat's own, not the session's.
    var caption: String?

    var selectedLabel: String {
        options.first(where: { $0.value == selectedValue })?.label ?? selectedValue
    }

    /// The effort picker: a string `effort` property with an `enum`.
    init?(effortOf session: SessionState, chatValues: [String: AnyCodable]?) {
        guard let config = session.config,
              let property = config.schema.properties["effort"],
              let choices = SessionConfigSection.options(for: property) else { return nil }
        let options = choices.map { SessionPermissionOption(value: $0.value, label: $0.label) }
        let effective = AppStore.effectiveConfigValue(
            "effort", chatValues: chatValues, sessionValues: config.values
        )?.value as? String
        let fallback = property.default?.value as? String
        self.key = "effort"
        self.title = property.title
        self.options = options
        self.selectedValue = [effective, fallback].compactMap { $0 }
            .first { value in options.contains(where: { $0.value == value }) } ?? options[0].value
        self.isMutable = Self.isMutable(property)
        self.systemImage = "gauge.with.dots.needle.50percent"
        self.caption = chatValues?[key] != nil ? "This chat" : nil
    }

    private static func isMutable(_ property: SessionConfigPropertySchema) -> Bool {
        (property.chatMutable == true || property.sessionMutable == true) && property.readOnly != true
    }

    init?(session: SessionState, chatValues: [String: AnyCodable]? = nil) {
        guard let config = session.config else { return nil }
        let match = permissionConfigKeys.lazy.compactMap { candidate -> (String, SessionConfigPropertySchema, [AnyCodable], [String])? in
            guard let property = config.schema.properties[candidate.key],
                  property.type == "string",
                  // `enum` holds JSON values since 0.9.0; this picker only
                  // understands an all-string enum.
                  let rawValues = property.enum,
                  case let values = rawValues.compactMap({ $0.value as? String }),
                  values.count == rawValues.count,
                  values.contains("default"),
                  values.allSatisfy({ candidate.values.contains($0) }) else {
                return nil
            }
            return (candidate.key, property, rawValues, values)
        }.first
        guard let (key, property, _, values) = match else { return nil }

        let options = values.enumerated().map { index, value in
            let label: String
            if let labels = property.enumLabels, labels.indices.contains(index) {
                label = labels[index]
            } else {
                label = value
            }

            return SessionPermissionOption(
                value: value,
                label: label
            )
        }

        guard !options.isEmpty else { return nil }

        let currentValue = AppStore.effectiveConfigValue(
            key, chatValues: chatValues, sessionValues: config.values
        )?.value as? String
        let selectedValue = currentValue.flatMap { value in
            options.contains(where: { $0.value == value }) ? value : nil
        } ?? "default"

        self.key = key
        self.title = property.title
        self.options = options
        self.selectedValue = selectedValue
        self.isMutable = Self.isMutable(property)
        self.caption = chatValues?[key] != nil ? "This chat" : nil
    }
}

private struct SessionModelPickerModel {
    let title = "Model"
    let options: [SessionModelOption]
    let selectedValue: String?
    let selectedLabel: String

    init?(session: SessionState, agents: [AgentInfo], selectedModelId: String?) {
        guard let agent = agents.first(where: { $0.provider == session.provider }),
              !agent.pickableModels.isEmpty else {
            return nil
        }

        let options = agent.pickableModels.map { model in
            SessionModelOption(id: model.id, label: model.name)
        }
        let currentModelId = selectedModelId
        let selectedOption = currentModelId.flatMap { id in
            options.first(where: { $0.id == id })
        }

        self.options = options
        self.selectedValue = selectedOption?.id ?? currentModelId
        self.selectedLabel = selectedOption?.label ?? currentModelId ?? "Default model"
    }
}

/// The session's approval mode and model, in the message box's bottom-left
/// corner across from Send.
private struct SessionInlineAccessories: View {
    let permissionModel: SessionPermissionPickerModel?
    let effortModel: SessionPermissionPickerModel?
    let modelPickerModel: SessionModelPickerModel?

    var body: some View {
        HStack(spacing: 14) {
            if let permissionModel {
                SessionPermissionPickerView(model: permissionModel, inline: true)
            }
            if let effortModel {
                SessionPermissionPickerView(model: effortModel, inline: true)
            }
            if let modelPickerModel {
                SessionModelPickerView(model: modelPickerModel, inline: true)
            }
        }
    }
}

private struct SessionPermissionPickerView: View {
    let model: SessionPermissionPickerModel
    var inline = false

    @Environment(AppStore.self) private var store

    var body: some View {
        if model.isMutable {
            menu
        } else {
            // Fixed when the session was created: show it, don't offer it.
            SessionAccessoryButtonLabel(
                systemImage: model.systemImage,
                text: model.selectedLabel,
                isMenu: false,
                inline: inline
            )
            .opacity(0.7)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(model.title)
            .accessibilityValue(model.selectedLabel)
            .accessibilityHint("Chosen when the session was created")
        }
    }

    private var menu: some View {
        Menu {
            ForEach(model.options) { option in
                Button {
                    guard option.value != model.selectedValue else { return }
                    Task {
                        await store.setConfigValue(
                            property: model.key,
                            value: AnyCodable(option.value)
                        )
                    }
                } label: {
                    if option.value == model.selectedValue {
                        Label(option.label, systemImage: "checkmark")
                    } else {
                        Text(option.label)
                    }
                }
            }
        } label: {
            SessionAccessoryButtonLabel(
                systemImage: model.systemImage,
                text: model.selectedLabel,
                inline: inline
            )
        }
        .accessibilityLabel(model.title)
        .accessibilityValue(model.caption.map { "\(model.selectedLabel), \($0)" } ?? model.selectedLabel)
        .tint(.primary)
    }
}

private struct SessionModelPickerView: View {
    let model: SessionModelPickerModel
    /// Drawn inside the message box: no glass capsule of its own.
    var inline = false

    @Environment(AppStore.self) private var store

    var body: some View {
        Menu {
            ForEach(model.options) { option in
                Button {
                    guard option.id != model.selectedValue else { return }
                    Task {
                        await store.changeModel(option.id)
                    }
                } label: {
                    if option.id == model.selectedValue {
                        Label(option.label, systemImage: "checkmark")
                    } else {
                        Text(option.label)
                    }
                }
            }
        } label: {
            SessionAccessoryButtonLabel(
                systemImage: "cpu",
                text: model.selectedLabel,
                inline: inline
            )
        }
        .accessibilityLabel(model.title)
        .accessibilityValue(model.selectedLabel)
        .tint(.primary)
    }
}

private struct SessionAccessoryButtonLabel: View {
    let systemImage: String
    let text: String
    /// False for a value shown but not offered: no chevron promising a menu.
    var isMenu = true
    /// Drawn inside the message box: no glass capsule of its own.
    var inline = false

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: systemImage)
                .font(.caption.weight(.semibold))

            Text(text)
                .font(.caption.weight(.medium))
                .lineLimit(1)

            if isMenu {
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
        }
        .foregroundStyle(.secondary)
        .modifier(AccessoryChrome(inline: inline))
    }
}

private struct AccessoryChrome: ViewModifier {
    let inline: Bool

    func body(content: Content) -> some View {
        if inline {
            content
                .frame(minHeight: 32)
                .contentShape(Rectangle())
        } else {
            content
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .glassInputBackground(cornerRadius: 16)
        }
    }
}

// MARK: - Glass Background

extension View {
    @ViewBuilder
    func glassInputBackground(cornerRadius: CGFloat) -> some View {
        if #available(iOS 26, *) {
            self.glassEffect(.regular, in: .rect(cornerRadius: cornerRadius))
        } else {
            self
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .stroke(Color(.systemGray4), lineWidth: 0.5)
                )
        }
    }
}

// MARK: - DelegationOriginLink

/// "Started by <parent>" at the top of a delegated session, a link back to the
/// parent while the session list has it.
struct DelegationOriginLink: View {
    let origin: DelegationOrigin
    @Environment(AppStore.self) private var store

    var body: some View {
        if let parent = store.sessionSummaries.first(where: { $0.resource == origin.session }) {
            Button {
                store.requestedSessionURI = parent.resource
            } label: {
                Label(
                    "Started by \(parent.title.isEmpty ? "New Chat" : parent.title)",
                    systemImage: "arrow.turn.up.left"
                )
                .font(.caption)
                .lineLimit(1)
                .foregroundStyle(Color.accentColor)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Opens the session that started this one")
        }
    }
}

// MARK: - TurnView (completed)

struct TurnView: View {
    let turn: Turn
    let activeTurnId: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // User message
            UserBubble(text: turn.message.text, attachments: turn.message.attachments)

            let flow = FlowRunView.fold(parts: turn.responseParts, turnState: turn.state, isActive: false)
            if let flow {
                FlowRunHeader(run: flow)
            }

            // Response parts
            ResponsePartsView(parts: turn.responseParts, hideFlowNotices: flow != nil)
                .environment(\.shownTurnID, turn.id)

            if turn.state == .cancelled {
                Label("Cancelled", systemImage: "xmark.circle")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Color(.systemGray5), in: Capsule())
            }

            // The details the user chose (time, tokens, …)
            TurnDetailsLine(facts: TurnFacts(turn))
        }
    }
}

// MARK: - ActiveTurnView (streaming)

struct ActiveTurnView: View {
    let turn: ActiveTurn

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            UserBubble(text: turn.message.text, attachments: turn.message.attachments)

            let flow = FlowRunView.fold(parts: turn.responseParts, turnState: nil, isActive: true)
            if let flow {
                FlowRunHeader(run: flow)
            }

            ResponsePartsView(parts: turn.responseParts, hideFlowNotices: flow != nil)

            // Streaming indicator
            HStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                Text("Thinking…")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Color(.systemGray6), in: Capsule())

            TurnDetailsLine(facts: TurnFacts(turn))
        }
    }
}

// MARK: - PendingMessageView (queued / steering)

/// Renders a pending user message — either a queued message (will start
/// a new turn after the current one finishes, or immediately if the
/// session is idle) or a steering message (will be injected into the
/// current turn at the server's next opportunity).
struct PendingMessageView: View {
    let message: PendingMessage
    let caption: String
    let captionIcon: String
    /// Takes the message back; nil when it can't be (already sent).
    var onRemove: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            UserBubble(text: message.message.text, attachments: message.message.attachments)
                .opacity(0.7)

            HStack(spacing: 4) {
                Image(systemName: captionIcon)
                    .font(.caption2)
                Text(caption)
                    .font(.caption2)
                if let onRemove {
                    Button("Cancel", action: onRemove)
                        .font(.caption2.weight(.semibold))
                        .padding(.leading, 6)
                }
            }
            .foregroundStyle(.secondary)
            .padding(.trailing, 4)
        }
    }
}

// MARK: - ReconnectProgressBar

/// Floating horizontal progress indicator shown at the top of the chat view
/// while a connect or reconnect is in flight, saying which stage it is in.
private struct ReconnectProgressBar: View {
    let stage: ConnectionStage
    let serverName: String?

    var body: some View {
        HStack(spacing: 8) {
            ProgressView()
                .controlSize(.small)
            ConnectionStageText(stage: stage, serverName: serverName, fallback: "Reconnecting…")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial, in: Capsule())
        .shadow(color: .black.opacity(0.08), radius: 4, y: 2)
        .padding(.top, 8)
    }
}


/// A nav-bar button that forces a reconnect, useful for testing the reconnect flow
/// without having to lock the screen or kill the network.

// MARK: - AuthRequiredPanel

/// Inline panel shown in the chat view when the selected session's agent has
/// rejected our request with `AuthRequired` (-32007). Lets the user paste a
/// bearer token (e.g. a GitHub PAT) that we forward to the server via the
/// `authenticate` JSON-RPC command, then retries the subscribe.
private struct AuthRequiredPanel: View {
    @Environment(AppStore.self) private var store
    let session: SessionState?

    @State private var token: String = ""
    @FocusState private var tokenFocused: Bool

    private var providerLabel: String {
        if let provider = session?.provider, !provider.isEmpty {
            return provider
        }
        return "this agent"
    }

    private var resources: [ProtectedResourceMetadata] {
        store.currentAuthRequiredResources
    }

    private var primaryResource: ProtectedResourceMetadata? { resources.first }

    private var isAuthenticating: Bool {
        guard let uri = store.selectedSessionURI else { return false }
        return store.authenticatingSessions.contains(uri)
    }

    private var canSubmit: Bool {
        !isAuthenticating &&
        !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !resources.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "lock.shield")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.tint)
                Text("Sign-in required")
                    .font(.headline)
                Spacer()
            }

            Text("\(providerLabel) needs a bearer token before this session can load. Paste a token below and we'll send it to the server.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let resource = primaryResource {
                resourceDetails(resource)
            }

            SecureField("Bearer token", text: $token)
                .textContentType(.password)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .focused($tokenFocused)
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(Color(.systemBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(Color(.separator), lineWidth: 0.5)
                )
                .disabled(isAuthenticating || resources.isEmpty)

            HStack(spacing: 8) {
                Button {
                    Task {
                        let captured = token
                        let ok = await store.authenticateCurrentSession(token: captured)
                        if ok { token = "" }
                    }
                } label: {
                    HStack(spacing: 6) {
                        if isAuthenticating {
                            ProgressView().controlSize(.small)
                        }
                        Text(isAuthenticating ? "Signing in…" : "Sign in")
                            .font(.subheadline.weight(.medium))
                    }
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .buttonBorderShape(.roundedRectangle(radius: 10))
                .disabled(!canSubmit)

                Button {
                    Task {
                        if let uri = store.selectedSessionURI {
                            await store.selectSession(uri: uri, debugTrigger: "manual retry")
                        }
                    }
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.subheadline.weight(.medium))
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
                .buttonBorderShape(.roundedRectangle(radius: 10))
                .disabled(isAuthenticating)
                .accessibilityLabel("Retry without signing in")
            }

            if resources.isEmpty {
                Text("The server didn't advertise an authentication target. Try reconnecting or check the agent's configuration on the host.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.systemGray6), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }

    @ViewBuilder
    private func resourceDetails(_ resource: ProtectedResourceMetadata) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let name = resource.resourceName, !name.isEmpty {
                Text(name)
                    .font(.subheadline.weight(.medium))
            }
            Text(resource.resource)
                .font(.footnote.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .truncationMode(.middle)
            if let docs = resource.resourceDocumentation, let url = URL(string: docs) {
                Link(destination: url) {
                    Label("How to get a token", systemImage: "arrow.up.forward")
                        .font(.footnote.weight(.medium))
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.systemBackground), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

// MARK: - Preview Helpers

private struct InputBarPreviewWrapper: View {
    @State private var text = ""
    @State private var isFocused = false

    var body: some View {
        InputBar(text: $text, isFocused: $isFocused) { }
    }
}

// MARK: - Previews

#Preview("Conversation Flow", traits: .fixedLayout(width: 390, height: 2400)) {
    ScrollView {
        VStack(alignment: .leading, spacing: 12) {
            // Turn 1: Simple question → markdown response
            UserBubble(
                text: "What does the auth module do?",
                attachments: nil
            )
            MarkdownPartView(part: MarkdownResponsePart(
                kind: .markdown,
                id: "m1",
                content: "The auth module handles **JWT-based authentication**. It provides `login()`, `logout()`, and `refreshToken()` functions that manage session state without server-side cookies."
            ))

            // Turn 2: XML context + attachments → reasoning + tool calls + markdown
            UserBubble(
                text: """
                <reminder>
                IMPORTANT: check existing tests before making changes.
                </reminder>
                <userRequest>
                Can you refactor it to use async/await?
                </userRequest>
                """,
                attachments: [
                    .resource(MessageResourceAttachment(label: "auth.swift", displayKind: "document", uri: "src/auth.swift", type: .resource))
                ]
            )
            ReasoningPartView(part: ReasoningResponsePart(
                kind: .reasoning,
                id: "r1",
                content: "I need to check the current implementation first, then convert the completion handler patterns to async/await."
            ))
            ToolCallPartView(toolCall: .completed(ToolCallCompletedState(
                toolCallId: "tc1",
                toolName: "readFile",
                displayName: "Read file",
                invocationMessage: .string("Reading src/auth.swift"),
                toolInput: .contentRef(ContentRef(uri: "file:///tool-inputs/tc1.json")),
                success: true,
                pastTenseMessage: .string("Read src/auth.swift"),
                confirmed: .notNeeded,
                status: .completed
            )))
            ToolCallPartView(toolCall: .completed(ToolCallCompletedState(
                toolCallId: "tc2",
                toolName: "editFile",
                displayName: "Edit file",
                invocationMessage: .string("Editing src/auth.swift"),
                toolInput: .contentRef(ContentRef(uri: "file:///tool-inputs/tc2.json")),
                success: true,
                pastTenseMessage: .string("Edited src/auth.swift"),
                confirmed: .notNeeded,
                status: .completed
            )))
            MarkdownPartView(part: MarkdownResponsePart(
                kind: .markdown,
                id: "m2",
                content: "I've refactored the auth module to use `async/await`. The key changes:\n\n- `login()` → `async throws`\n- `refreshToken()` → `async throws`\n- Removed callback-based API"
            ))

            // Turn 3: Tool needing confirmation
            UserBubble(
                text: "Now deploy it",
                attachments: nil
            )
            ToolCallPartView(toolCall: .pendingConfirmation(ToolCallPendingConfirmationState(
                toolCallId: "tc3",
                toolName: "bash",
                displayName: "Run command",
                invocationMessage: .string("Run: npm run deploy --production"),
                toolInput: .inline("{\"command\": \"npm run deploy --production\"}"),
                status: .pendingConfirmation,
                confirmationTitle: .string("Allow production deployment?")
            )))

            // Turn 4: Active turn with running tool
            UserBubble(
                text: "While that's pending, explain the token refresh flow",
                attachments: nil
            )
            ToolCallPartView(toolCall: .running(ToolCallRunningState(
                toolCallId: "tc4",
                toolName: "readFile",
                displayName: "Read file",
                invocationMessage: .string("Reading src/auth/token.swift"),
                toolInput: .contentRef(ContentRef(uri: "file:///tool-inputs/tc4.json")),
                confirmed: .notNeeded,
                status: .running
            )))

            // Floating input
            InputBarPreviewWrapper()
        }
        .padding(.horizontal, 14)
        .padding(.top, 8)
        .padding(.bottom, 16)
    }
    .environment(AppStore())
}
