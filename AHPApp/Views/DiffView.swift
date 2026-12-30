import AgentHostProtocol
import SwiftUI
import UIKit

extension EditedFile {
    var name: String { FolderURI.name(uri) }

    /// Said beside the name; nil for a plain edit, which needs no words.
    var changeLabel: String? {
        switch change {
        case .edited, .newVersionOnly: nil
        case .created: "New"
        case .deleted: "Deleted"
        case .renamed(let from): "Was \(FolderURI.name(from))"
        }
    }

    var systemImage: String {
        switch change {
        case .created: "doc.badge.plus"
        case .deleted: "trash"
        case .renamed: "arrow.right.doc.on.clipboard"
        case .edited, .newVersionOnly: "doc.badge.gearshape"
        }
    }
}

// MARK: - EditedFileLabel

/// A file's name, what happened to it, and its line counts.
struct EditedFileLabel: View {
    let file: EditedFile
    /// The folder under the name, for lists where names can repeat.
    var showsFolder = false

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: file.systemImage)
                .foregroundStyle(file.change == .deleted ? .red : .secondary)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(file.name)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let label = file.changeLabel {
                        Text(label)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                if showsFolder, let folder = FolderURI.parent(file.uri) {
                    Text(FolderURI.path(folder))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.head)
                }
            }
            Spacer(minLength: 8)
            LineCounts(added: file.added, removed: file.removed)
        }
        .accessibilityElement(children: .combine)
    }
}

/// "+12 −3", leaving out a count the host did not give.
struct LineCounts: View {
    let added: Int?
    let removed: Int?

    var body: some View {
        HStack(spacing: 4) {
            if let added {
                Text("+\(added)")
                    .foregroundStyle(.green)
                    .accessibilityLabel("\(added) added")
            }
            if let removed {
                Text("−\(removed)")
                    .foregroundStyle(.red)
                    .accessibilityLabel("\(removed) removed")
            }
        }
        .font(.caption.monospacedDigit())
    }
}

// MARK: - EditedFileButtons

/// A row for each file a tool call changes or changed; a tap opens its diff.
struct EditedFileButtons: View {
    let files: [EditedFile]
    @Environment(AppStore.self) private var store
    @State private var opened: EditedFile?

    var body: some View {
        VStack(spacing: 6) {
            ForEach(Array(files.enumerated()), id: \.offset) { _, file in
                Button {
                    opened = file
                } label: {
                    HStack(spacing: 6) {
                        EditedFileLabel(file: file)
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .font(.subheadline)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(Color(.systemGray5), in: RoundedRectangle(cornerRadius: 8))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint("Shows the changes")
            }
        }
        .sheet(item: $opened) { file in
            NavigationStack {
                DiffView(file: file)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { opened = nil }
                        }
                    }
            }
            .environment(store)
        }
    }
}

// MARK: - DiffView

/// What changed in one file, read from the host's two versions of it.
struct DiffView: View {
    let file: EditedFile

    @Environment(AppStore.self) private var store
    @State private var diff: FileDiff?
    @State private var error: String?

    /// What to load: again when the file changes under the view or the
    /// connection comes back.
    private struct Source: Equatable {
        let before: String?
        let after: String?
        let connected: Bool
    }

    var body: some View {
        Group {
            if let diff {
                content(diff)
            } else if let error {
                ContentUnavailableView(
                    "Can't show the changes",
                    systemImage: "doc.questionmark",
                    description: Text("The host may no longer keep these versions of the file.\n\(error)")
                )
            } else {
                ProgressView()
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle(file.name)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: Source(
            before: file.beforeContent,
            after: file.afterContent,
            connected: store.connectionState == .connected
        )) {
            await load()
        }
    }

    @ViewBuilder
    private func content(_ diff: FileDiff) -> some View {
        switch diff {
        case .lines(let lines):
            VStack(spacing: 0) {
                header(added: lines.added, removed: lines.removed)
                Divider()
                DiffLines(diff: lines)
            }
        case .newVersion(let lines):
            VStack(spacing: 0) {
                Text("The host sent only the new version of this file, so what changed can't be marked.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                Divider()
                DiffLines(newVersion: lines)
            }
        case .whitespaceOnly:
            ContentUnavailableView(
                "Only line endings changed",
                systemImage: "return",
                description: Text("The text of every line is the same.")
            )
        case .unchanged:
            ContentUnavailableView(emptyTitle, systemImage: file.systemImage)
        case .binary:
            ContentUnavailableView(
                "No preview",
                systemImage: "doc.zipper",
                description: Text("This is not a text file.")
            )
        }
    }

    /// An empty file created or deleted has no lines to show.
    private var emptyTitle: String {
        switch file.change {
        case .created: "New empty file"
        case .deleted: "Deleted an empty file"
        case .renamed: "Renamed without changes"
        case .edited, .newVersionOnly: "No changes"
        }
    }

    private func header(added: Int, removed: Int) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                if let label = file.changeLabel {
                    Text(label).font(.caption.weight(.semibold))
                }
                Text(FolderURI.path(file.uri))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.head)
            }
            Spacer(minLength: 8)
            LineCounts(added: added, removed: removed)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private func load() async {
        do {
            let loaded = try await store.diff(of: file)
            guard !Task.isCancelled else { return }
            diff = loaded
            error = nil
        } catch {
            guard !Task.isCancelled else { return }
            // Never leave an older version's diff up as if it were this one's.
            diff = nil
            self.error = error.localizedDescription
        }
    }
}

// MARK: - DiffLines

/// A diff's lines, one row each: code never wraps and scrolls sideways, and
/// every row is as wide as the widest so its colour runs edge to edge.
private struct DiffLines: View {
    private enum Item {
        case row(LineDiff.Row)
        case skipped(Int)
        case truncated(Int)
    }

    private let items: [Item]
    private let numberWidth: Int
    private let contentWidth: CGFloat

    /// A phone scrolling further than this helps no one, and a line longer
    /// than this is generated.
    private static let rowLimit = 5_000
    private static let lineLimit = 1_000

    init(diff: LineDiff) {
        var items: [Item] = []
        for hunk in diff.hunks {
            if hunk.skipped > 0 { items.append(.skipped(hunk.skipped)) }
            items += hunk.rows.map(Item.row)
        }
        if diff.skippedAtEnd > 0 { items.append(.skipped(diff.skippedAtEnd)) }
        self.init(items: items)
    }

    init(newVersion lines: [String]) {
        self.init(items: lines.enumerated().map {
            .row(LineDiff.Row(kind: .context, oldNumber: nil, newNumber: $0.offset + 1, text: $0.element))
        })
    }

    private init(items all: [Item]) {
        var items = Array(all.prefix(Self.rowLimit))
        var longest = ""
        var highest = 0
        for case .row(let row) in items {
            highest = max(highest, row.oldNumber ?? 0, row.newNumber ?? 0)
            let text = Self.shown(row.text)
            if text.count > longest.count { longest = text }
        }
        if all.count > items.count { items.append(.truncated(all.count - items.count)) }
        self.items = items
        numberWidth = String(highest).count
        let font = UIFont.monospacedSystemFont(
            ofSize: UIFont.preferredFont(forTextStyle: .footnote).pointSize, weight: .regular
        )
        // Number, a space, the sign, a space, the code; 12 pt either side.
        let widest = String(repeating: "0", count: numberWidth + 3) + longest
        contentWidth = ceil((widest as NSString).size(withAttributes: [.font: font]).width) + 24
    }

    var body: some View {
        GeometryReader { proxy in
            ScrollView([.vertical, .horizontal]) {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                        switch item {
                        case .row(let row): line(row)
                        case .skipped(let count): note("⋯ \(count) unchanged \(count == 1 ? "line" : "lines")")
                        case .truncated(let count): note("\(count) more lines are not shown")
                        }
                    }
                }
                .frame(width: max(contentWidth, proxy.size.width), alignment: .leading)
                .frame(minHeight: proxy.size.height, alignment: .top)
                .textSelection(.enabled)
            }
            .defaultScrollAnchor(.topLeading)
        }
    }

    private func line(_ row: LineDiff.Row) -> some View {
        let number = String(row.newNumber ?? row.oldNumber ?? 0)
        let padding = String(repeating: " ", count: max(0, numberWidth - number.count))
        return HStack(spacing: 0) {
            Text(padding + number + " ")
                .foregroundStyle(.tertiary)
            Text(row.kind.sign + " ")
                .foregroundStyle(row.kind.tint ?? .secondary)
            Text(Self.shown(row.text))
        }
        .lineLimit(1)
        .fixedSize()
        .font(.system(.footnote, design: .monospaced))
        .padding(.horizontal, 12)
        .padding(.vertical, 1)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(row.kind.tint?.opacity(0.15) ?? .clear)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(row.kind.spoken)line \(number): \(row.text)")
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(.secondarySystemBackground))
    }

    /// Tabs as four spaces: a tab's own width depends on where it starts,
    /// which the measured width cannot account for.
    private static func shown(_ text: String) -> String {
        let cut = text.count > lineLimit ? text.prefix(lineLimit) + " … line cut short" : Substring(text)
        return cut.replacingOccurrences(of: "\t", with: "    ")
    }
}

private extension LineDiff.Row.Kind {
    var sign: String {
        switch self {
        case .context: " "
        case .added: "+"
        case .removed: "−"
        }
    }

    var tint: Color? {
        switch self {
        case .context: nil
        case .added: .green
        case .removed: .red
        }
    }

    var spoken: String {
        switch self {
        case .context: ""
        case .added: "Added "
        case .removed: "Removed "
        }
    }
}
