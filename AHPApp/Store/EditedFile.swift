import AgentHostProtocol
import Foundation

/// One file an agent changed or wants to change, from any of the three places
/// the protocol carries one: a tool call waiting for approval (`edits`), a
/// finished call's result (`fileEdit`), and a changeset's files.
nonisolated struct EditedFile: Identifiable, Equatable, Sendable {
    enum Change: Equatable, Sendable {
        case edited, created, deleted
        case renamed(from: String)
        /// The host sent only the new version and did not say the file is
        /// new. The protocol leaves `before` out for a creation and for an
        /// in-place edit alike, so this must not be shown as all added.
        case newVersionOnly
    }

    let id: String
    /// Where the file is now, or was, for a deletion.
    let uri: String
    let change: Change
    /// Where each version's content can be read (`resourceRead`).
    let beforeContent: String?
    let afterContent: String?
    /// Line counts as the host gave them.
    let added: Int?
    let removed: Int?

    init?(id: String? = nil, before: FileEditSide?, after: FileEditSide?, stats: FileEditDiffStats?) {
        guard let uri = after?.uri ?? before?.uri else { return nil }
        self.id = id ?? uri
        self.uri = uri
        self.beforeContent = before?.content.uri
        self.afterContent = after?.content.uri
        self.added = stats?.added
        self.removed = stats?.removed
        switch (before, after) {
        case (let before?, let after?):
            change = before.uri == after.uri ? .edited : .renamed(from: before.uri)
        case (_?, nil):
            change = .deleted
        default:
            change = stats?.removed == 0 ? .created : .newVersionOnly
        }
    }

    init?(_ edit: FileEdit, id: String? = nil) {
        self.init(id: id, before: edit.before, after: edit.after, stats: edit.diff)
    }

    init?(_ edit: ToolResultFileEditContent) {
        self.init(before: edit.before, after: edit.after, stats: edit.diff)
    }

    init?(_ file: ChangesetFile) {
        self.init(file.edit, id: file.id)
    }

    /// What a tool call will change, while it waits for approval.
    static func proposed(by toolCall: ToolCallState) -> [EditedFile] {
        guard case .pendingConfirmation(let pending) = toolCall else { return [] }
        return (pending.edits?.items ?? []).compactMap { EditedFile($0) }
    }

    /// What a tool call changed, once it has a result.
    static func made(by toolCall: ToolCallState) -> [EditedFile] {
        let content: [ToolResultContent]?
        switch toolCall {
        case .completed(let state): content = state.content
        case .pendingResultConfirmation(let state): content = state.content
        default: content = nil
        }
        return (content ?? []).compactMap {
            guard case .fileEdit(let edit) = $0 else { return nil }
            return EditedFile(edit)
        }
    }
}

/// An edit's content, ready to draw.
nonisolated enum FileDiff: Equatable, Sendable {
    case lines(LineDiff)
    /// Only the new version is known; see `EditedFile.Change.newVersionOnly`.
    case newVersion([String])
    /// The bytes differ but no line does: line endings or the final newline.
    case whitespaceOnly
    case unchanged
    case binary

    /// `nil` data is a version that does not exist.
    static func make(change: EditedFile.Change, before: Data?, after: Data?) -> FileDiff {
        guard let old = String(data: before ?? Data(), encoding: .utf8),
              let new = String(data: after ?? Data(), encoding: .utf8),
              !old.contains("\0"), !new.contains("\0") else { return .binary }
        if change == .newVersionOnly { return .newVersion(LineDiff.lines(new)) }
        if (before ?? Data()) == (after ?? Data()) { return .unchanged }
        let diff = LineDiff(before: old, after: new)
        return diff.hunks.isEmpty ? .whitespaceOnly : .lines(diff)
    }
}

/// The changesets that can be opened as they are listed. A template with a
/// variable (`{turnId}`, …) has to be filled in first, which the app does not do.
nonisolated enum ChangesetCatalogue {
    static func openable(chat: [Changeset]?, session: [Changeset]?) -> [Changeset] {
        var seen: Set<String> = []
        return ((chat ?? []) + (session ?? [])).filter {
            !$0.uriTemplate.contains("{") && seen.insert($0.uriTemplate).inserted
        }
    }
}
