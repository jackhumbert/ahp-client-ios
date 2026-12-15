import AgentHostProtocol
import SwiftUI

/// A new automation: a message, an agent and folder, when it runs and where
/// each run sends the message. Only the choices the host advertises appear.
struct AutomationEditorView: View {
    /// A chat to offer as the target (`targets.chat`), when opened from one.
    var chat: (session: String, chat: String)? = nil
    var initialTitle = ""

    @Environment(AppStore.self) private var store
    @Environment(\.dismiss) private var dismiss

    @State private var title = ""
    @State private var message = ""
    @State private var provider = ""
    @State private var folder = ""
    @State private var whenKind: WhenKind = .manual
    @State private var onceAt = Date().addingTimeInterval(3600)
    @State private var repeatKind: RepeatKind = .daily
    @State private var repeatTime = Calendar.current.date(bySettingHour: 9, minute: 0, second: 0, of: Date()) ?? Date()
    @State private var customCron = "0 9 * * *"
    @State private var whereKind: AutomationWhere = .newSession
    @State private var problems: [String] = []
    @State private var saving = false

    private enum WhenKind: Hashable { case manual, once, repeating }
    private enum RepeatKind: Hashable { case hourly, daily, weekdays, custom }

    private var caps: AutomationCapabilities? { store.automationCapabilities }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Title", text: $title)
                    TextField("Message to send", text: $message, axis: .vertical)
                        .lineLimit(3...8)
                }

                if case .chat = whereKind {} else {
                    Section("Runs With") {
                        Picker("Agent", selection: $provider) {
                            ForEach(store.agents, id: \.provider) { agent in
                                Text(agent.displayName).tag(agent.provider)
                            }
                        }
                        let folders = folderChoices
                        if !folders.isEmpty {
                            Picker("Folder", selection: $folder) {
                                ForEach(folders, id: \.self) { uri in
                                    Text(FolderURI.name(uri)).tag(uri)
                                }
                            }
                        }
                    }
                }

                Section {
                    Picker("When", selection: $whenKind) {
                        Text("By hand").tag(WhenKind.manual)
                        if caps?.oneTime != nil { Text("Once").tag(WhenKind.once) }
                        Text("Repeating").tag(WhenKind.repeating)
                    }
                    switch whenKind {
                    case .manual:
                        EmptyView()
                    case .once:
                        DatePicker("At", selection: $onceAt, in: Date()...)
                    case .repeating:
                        Picker("Every", selection: $repeatKind) {
                            Text("Hour").tag(RepeatKind.hourly)
                            Text("Day").tag(RepeatKind.daily)
                            Text("Weekday").tag(RepeatKind.weekdays)
                            Text("Custom").tag(RepeatKind.custom)
                        }
                        if repeatKind == .custom {
                            TextField("Cron: minute hour day month weekday", text: $customCron)
                                .font(.body.monospaced())
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        } else if repeatKind == .hourly {
                            DatePicker("Minute past", selection: $repeatTime, displayedComponents: .hourAndMinute)
                        } else {
                            DatePicker("At", selection: $repeatTime, displayedComponents: .hourAndMinute)
                        }
                    }
                } footer: {
                    if whenKind == .repeating {
                        Text("Times are in \(TimeZone.current.identifier).")
                            + Text(caps?.schedules?.minIntervalMinutes.map { " The host runs it at most every \($0) minutes." } ?? "")
                    }
                }

                if caps?.targets != nil || chat != nil {
                    Section {
                        Picker("Each run", selection: $whereKind) {
                            Text("Starts a new session").tag(AutomationWhere.newSession)
                            if caps?.targets?.previousSession != nil {
                                Text("Continues the last run's session").tag(AutomationWhere.previousSession)
                            }
                            if caps?.targets?.chat != nil, let chat {
                                Text("Goes to this chat").tag(AutomationWhere.chat(session: chat.session, chat: chat.chat))
                            }
                        }
                    }
                }

                if !problems.isEmpty {
                    Section("The host says") {
                        ForEach(problems, id: \.self) { Text($0).foregroundStyle(.red) }
                    }
                }
            }
            .navigationTitle("New Automation")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                        .disabled(saving || message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                  || store.connectionState != .connected)
                }
            }
            .onAppear(perform: setDefaults)
            .onChange(of: provider) { _, new in
                if !folderChoices.contains(folder) { folder = folderChoices.first ?? "" }
                _ = new
            }
        }
    }

    private var folderChoices: [String] {
        var folders = store.recentFolders(for: provider.isEmpty ? nil : provider)
        if let current = store.currentWorkingDirectory, !folders.contains(current) {
            folders.insert(current, at: 0)
        }
        if folders.isEmpty, let root = store.defaultDirectory { folders = [root] }
        return folders
    }

    private func setDefaults() {
        guard provider.isEmpty else { return }
        title = initialTitle
        provider = store.currentSession?.provider ?? store.agents.first?.provider ?? ""
        folder = store.currentWorkingDirectory ?? folderChoices.first ?? ""
        if let chat, caps?.targets?.chat != nil {
            whereKind = .chat(session: chat.session, chat: chat.chat)
        }
        if chat != nil, caps?.oneTime != nil { whenKind = .once }
    }

    private var when: AutomationWhen {
        switch whenKind {
        case .manual:
            return .manual
        case .once:
            return .once(onceAt)
        case .repeating:
            let c = Calendar.current.dateComponents([.hour, .minute], from: repeatTime)
            let hour = c.hour ?? 9, minute = c.minute ?? 0
            let expression: String
            switch repeatKind {
            case .hourly: expression = AutomationCron.hourly(minute: minute)
            case .daily: expression = AutomationCron.daily(hour: hour, minute: minute)
            case .weekdays: expression = AutomationCron.weekdays(hour: hour, minute: minute)
            case .custom: expression = customCron.trimmingCharacters(in: .whitespaces)
            }
            return .schedule(expression: expression, timeZone: TimeZone.current.identifier)
        }
    }

    private var definition: AutomationDefinition {
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        var session = AutomationSessionTemplate()
        if case .chat = whereKind {} else {
            session.provider = provider.isEmpty ? nil : provider
            session.workingDirectories = folder.isEmpty ? nil : [folder]
        }
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return AutomationDefinition(
            title: name.isEmpty ? String(text.prefix(40)) : name,
            message: Message(text: text, origin: MessageOrigin(kind: .automation)),
            session: session,
            enabled: true,
            triggers: when.triggers,
            target: whereKind.target
        )
    }

    private func save() {
        saving = true
        problems = []
        let definition = definition
        Task {
            defer { saving = false }
            do {
                if let found = try await store.validateAutomation(definition) {
                    let errors = found.filter { $0.severity == .error }
                    if !errors.isEmpty {
                        problems = errors.map { problem in
                            let text: String = switch problem.message {
                            case .string(let s), .markdown(let s): s
                            }
                            return problem.path.map { "\($0): \(text)" } ?? text
                        }
                        return
                    }
                }
            } catch {
                problems = [error.localizedDescription]
                return
            }
            await store.createAutomation(definition)
            dismiss()
        }
    }
}
