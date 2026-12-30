import AgentHostProtocol
import Foundation

// MARK: - TypedMessage

/// The message box's text and where its cursor is, in UTF-16 code units: the
/// unit of both `UITextView` and the protocol's `completions` command.
nonisolated struct TypedMessage: Equatable, Sendable {
    var text = ""
    var cursor = 0

    /// Where the word before the cursor starts, if one of `triggers` opens it
    /// (`/rev`, `@src/ma`). Mid-word is not a trigger: `me@example.com` and
    /// `src/main` ask for nothing.
    func completableStart(triggers: [String]) -> Int? {
        let units = text as NSString
        guard cursor > 0, cursor <= units.length else { return nil }
        let before = units.substring(to: cursor) as NSString
        let space = before.rangeOfCharacter(from: .whitespacesAndNewlines, options: .backwards)
        let start = space.location == NSNotFound ? 0 : NSMaxRange(space)
        let word = before.substring(from: start)
        return triggers.contains { !$0.isEmpty && word.hasPrefix($0) } ? start : nil
    }

    /// The message with `item`, suggested for `asked`, put in.
    ///
    /// Typing goes on while the host answers, so a range that ended at the
    /// cursor then ends at the cursor now. Nil when the message changed in a
    /// way the item's range no longer describes.
    func accepting(_ item: CompletionItem, suggestedFor asked: TypedMessage) -> TypedMessage? {
        let units = text as NSString
        let askedUnits = asked.text as NSString
        guard cursor >= 0, cursor <= units.length else { return nil }
        var start = cursor
        var end = cursor
        if let from = item.rangeStart, let to = item.rangeEnd {
            guard from >= 0, from <= to, to <= askedUnits.length else { return nil }
            start = from
            end = to
            if self != asked {
                guard to == asked.cursor, from <= cursor,
                      askedUnits.substring(to: from) == units.substring(to: from) else { return nil }
                end = cursor
            }
        }
        // The item's own trailing space replaces one already there.
        if item.insertText.hasSuffix(" "), end < units.length,
           units.substring(with: NSRange(location: end, length: 1)) == " " {
            end += 1
        }
        return TypedMessage(
            text: units.replacingCharacters(in: NSRange(location: start, length: end - start), with: item.insertText),
            cursor: start + (item.insertText as NSString).length
        )
    }
}

// MARK: - Accepted completions

/// A completion put into the message, and what the host attached to it.
nonisolated struct AcceptedCompletion: Equatable, Sendable {
    /// The inserted text, without the space after it.
    let mention: String
    let attachment: MessageAttachment

    init(_ item: CompletionItem) {
        mention = item.insertText.trimmingCharacters(in: .whitespacesAndNewlines)
        attachment = item.attachment
    }

    /// The attachments to send with `text`: those whose mention is still in
    /// it as a word of its own, once each, with the range they are at. One
    /// the user deleted or edited is not sent.
    static func attachments(_ accepted: [AcceptedCompletion], in text: String) -> [MessageAttachment] {
        var seen: [AcceptedCompletion] = []
        return accepted.compactMap { item in
            guard !seen.contains(item), let range = item.range(in: text) else { return nil }
            seen.append(item)
            return item.attachment.at(TextRange(
                start: position(range.location, in: text),
                end: position(NSMaxRange(range), in: text)
            ))
        }
    }

    private func range(in text: String) -> NSRange? {
        guard !mention.isEmpty else { return nil }
        let units = text as NSString
        let space = CharacterSet.whitespacesAndNewlines
        var from = 0
        while from < units.length {
            let found = units.range(of: mention, range: NSRange(location: from, length: units.length - from))
            guard found.location != NSNotFound else { return nil }
            let before = found.location == 0
                ? "" : units.substring(with: NSRange(location: found.location - 1, length: 1))
            // Punctuation may follow ("look at @a.py, then"), but not more path.
            let rest = units.substring(from: NSMaxRange(found))
            let word = rest.components(separatedBy: space).first ?? ""
            let endsHere = word.allSatisfy { $0.isPunctuation && !"/\\-_@".contains($0) }
            if before.trimmingCharacters(in: space).isEmpty, endsHere { return found }
            from = found.location + 1
        }
        return nil
    }

    /// Zero-based line, and UTF-16 offset in it.
    private static func position(_ offset: Int, in text: String) -> TextPosition {
        let before = (text as NSString).substring(to: offset).components(separatedBy: "\n")
        return TextPosition(line: before.count - 1, character: (before.last ?? "").utf16.count)
    }
}

extension MessageAttachment {
    /// The attachment, everything in it kept, marked as being at `range`.
    nonisolated func at(_ range: TextRange) -> MessageAttachment {
        switch self {
        case .simple(var it): it.range = range; return .simple(it)
        case .embeddedResource(var it): it.range = range; return .embeddedResource(it)
        case .resource(var it): it.range = range; return .resource(it)
        case .annotations(var it): it.range = range; return .annotations(it)
        case .chat(var it): it.range = range; return .chat(it)
        case .unknown: return self
        }
    }
}

// MARK: - MessageCompleter

/// The suggestions for the message being typed, and those already taken.
@MainActor
@Observable
final class MessageCompleter {
    typealias Ask = (TypedMessage) async -> [CompletionItem]

    /// What the message box last reported.
    var typed = TypedMessage()
    private(set) var items: [CompletionItem] = []
    private(set) var accepted: [AcceptedCompletion] = []
    /// What `items` answer.
    @ObservationIgnored private var asked = TypedMessage()

    /// Ask again after an empty answer: a host starts its agent when someone
    /// types for it, and has nothing to suggest until it is up.
    @ObservationIgnored var retryDelays: [Duration] = [.seconds(1.5), .seconds(3)]
    /// Typing pauses this long before the host is asked.
    @ObservationIgnored var pause: Duration = .milliseconds(120)

    /// Bring `items` up to date with `typed`. Runs in a task that is cancelled
    /// by the next keystroke; until it answers, the last answer for the same
    /// word stays up.
    func refresh(triggers: [String], ask: Ask) async {
        let now = typed
        guard let start = now.completableStart(triggers: triggers) else {
            clear()
            return
        }
        if asked.completableStart(triggers: triggers) != start { clear() }
        for delay in [pause] + retryDelays {
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled else { return }
            let answer = await ask(now)
            guard !Task.isCancelled, typed == now else { return }
            items = answer
            asked = now
            if !answer.isEmpty { return }
        }
    }

    /// Put `item` into the message. Nil when it no longer fits what is there.
    func accept(_ item: CompletionItem) -> TypedMessage? {
        defer { clear() }
        guard let message = typed.accepting(item, suggestedFor: asked) else { return nil }
        accepted.append(AcceptedCompletion(item))
        typed = message
        return message
    }

    /// The accepted attachments still in `text`, which is being sent.
    func take(for text: String) -> [MessageAttachment] {
        defer {
            accepted = []
            clear()
        }
        return AcceptedCompletion.attachments(accepted, in: text)
    }

    func clear() {
        if !items.isEmpty { items = [] }
        asked = TypedMessage()
    }
}
