import AgentHostProtocol
import SwiftUI

/// Suggestions for the message being typed, above the message box.
struct CompletionList: View {
    let items: [CompletionItem]
    let onPick: (CompletionItem) -> Void

    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @ScaledMetric(relativeTo: .body) private var rowHeight = 48.0
    /// Shows part of a row at the bottom, so it is clear that more follow.
    private static let visibleRows = 4.5
    /// What fits between the title and the message box over the keyboard on
    /// the smallest phone, whatever the text size.
    private static let maxHeight = 220.0

    var body: some View {
        Group {
            // A phone on its side has about one line left over the keyboard.
            if verticalSizeClass == .compact {
                strip
            } else {
                list
            }
        }
        .padding(.horizontal, 12)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Suggestions")
    }

    private var list: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    Button {
                        onPick(item)
                    } label: {
                        CompletionRow(item: item)
                            .frame(height: rowHeight)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .frame(height: min(rowHeight * min(Double(items.count), Self.visibleRows), Self.maxHeight))
        .scrollBounceBehavior(.basedOnSize)
        .clipShape(.rect(cornerRadius: 20))
        .glassInputBackground(cornerRadius: 20)
    }

    private var strip: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(spacing: 0) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    let shown = CompletionText(item)
                    Button {
                        onPick(item)
                    } label: {
                        Label(shown.isPath ? shown.detail ?? shown.title : shown.title, systemImage: shown.icon)
                            .font(.subheadline)
                            .lineLimit(1)
                            .padding(.horizontal, 12)
                            .frame(maxHeight: .infinity)
                            .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .frame(height: 36)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .clipShape(.rect(cornerRadius: 18))
        .glassInputBackground(cornerRadius: 18)
    }
}

private struct CompletionRow: View {
    let item: CompletionItem

    var body: some View {
        let shown = CompletionText(item)
        HStack(spacing: 10) {
            Image(systemName: shown.icon)
                .foregroundStyle(.secondary)
                .frame(width: 22)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(shown.title)
                    if let hint = shown.hint {
                        Text(hint).foregroundStyle(.secondary)
                    }
                }
                .font(.subheadline)
                .lineLimit(1)
                if let detail = shown.detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        // A long path's end tells files apart.
                        .truncationMode(shown.isPath ? .head : .tail)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
    }
}

/// What a suggestion's row says.
struct CompletionText: Equatable {
    let icon: String
    let title: String
    /// A command's arguments.
    var hint: String?
    /// What a command does, or the path of a file.
    var detail: String?
    var isPath = false

    init(_ item: CompletionItem) {
        let inserted = item.insertText.trimmingCharacters(in: .whitespacesAndNewlines)
        switch item.attachment {
        case .simple(let simple):
            icon = simple.displayKind == "command" ? "slash.circle" : "text.append"
            title = simple.label
            // Claude Code's own words for the command (ahp-py's Claude host).
            let claude = simple.meta?["claudeCode"]
            hint = claude?.stringField("argumentHint")
            detail = claude?.stringField("description")?
                .split(whereSeparator: \.isNewline).first.map(String.init)
        case .resource(let resource):
            icon = resource.displayKind == "directory" ? "folder" : "doc"
            title = resource.label
            let path = inserted
                .trimmingCharacters(in: CharacterSet(charactersIn: "@\""))
            detail = path == title || path + "/" == title ? nil : path
            isPath = true
        case .embeddedResource(let embedded):
            icon = "doc"
            title = embedded.label
        case .annotations(let annotations):
            icon = "text.bubble"
            title = annotations.label
        case .chat(let chat):
            icon = "bubble.left.and.bubble.right"
            title = chat.label
        case .unknown(let raw):
            icon = "text.append"
            title = raw.stringField("label") ?? inserted
        }
    }
}
