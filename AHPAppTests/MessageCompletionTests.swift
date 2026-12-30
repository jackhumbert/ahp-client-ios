import AgentHostProtocol
import Foundation
import Testing
import UIKit
@testable import AHPApp

@MainActor
struct MessageCompletionTests {
    private let triggers = ["/", "@"]

    /// `|` marks the cursor.
    private func typed(_ marked: String) -> TypedMessage {
        let cursor = (marked as NSString).range(of: "|").location
        return TypedMessage(text: marked.replacingOccurrences(of: "|", with: ""), cursor: cursor)
    }

    private func file(_ path: String, _ start: Int?, _ end: Int?) -> CompletionItem {
        CompletionItem(insertText: "@\(path) ", rangeStart: start, rangeEnd: end, attachment: .resource(
            MessageResourceAttachment(
                label: path, displayKind: "document", meta: ["kept": AnyCodable("yes")],
                uri: "file:///repo/\(path)", type: .resource
            )
        ))
    }

    // MARK: When to ask

    @Test(arguments: [
        ("/|", 0), ("/rev|", 0), ("/re|v", 0), ("look at @src/m|", 8), ("first\n@|", 6), ("👍🏽 @a|", 5),
        // Which of these it answers is the host's business.
        ("then /rev|", 5),
    ])
    func aTriggerOpeningTheWordBeforeTheCursorAsks(marked: String, start: Int) {
        #expect(typed(marked).completableStart(triggers: triggers) == start)
    }

    @Test(arguments: ["|", "|/", "hello|", "me@example.com|", "src/main|", "/rev |", "@a.py and|"])
    func anythingElseDoesNot(marked: String) {
        #expect(typed(marked).completableStart(triggers: triggers) == nil)
    }

    @Test func aHostWithoutTriggersIsNotAsked() {
        #expect(typed("/|").completableStart(triggers: []) == nil)
    }

    // MARK: Taking one

    @Test func anItemReplacesItsRangeAndTheCursorFollows() {
        let message = typed("👍🏽 see @ma| please")
        let start = message.completableStart(triggers: triggers)
        #expect(message.accepting(file("src/main.py", start, message.cursor), suggestedFor: message)
            == typed("👍🏽 see @src/main.py | please").withoutDoubleSpace)
    }

    @Test func anItemWithoutARangeGoesInAtTheCursor() {
        let message = typed("see | now")
        #expect(message.accepting(file("a", nil, nil), suggestedFor: message)?.text == "see @a now")
    }

    @Test func lettersTypedSinceTheAnswerAreReplacedToo() {
        let asked = typed("see @m|")
        #expect(typed("see @mai|").accepting(file("main.py", 4, 6), suggestedFor: asked) == typed("see @main.py |"))
        #expect(typed("see @|").accepting(file("main.py", 4, 6), suggestedFor: asked) == typed("see @main.py |"))
    }

    @Test func aRangeThatNoLongerFitsIsRefused() {
        let asked = typed("see @m|")
        #expect(typed("saw it @m|").accepting(file("main.py", 4, 6), suggestedFor: asked) == nil)
        #expect(asked.accepting(file("main.py", 4, 99), suggestedFor: asked) == nil)
        #expect(asked.accepting(file("main.py", 6, 4), suggestedFor: asked) == nil)
        #expect(asked.accepting(file("main.py", -1, 4), suggestedFor: asked) == nil)
    }

    // MARK: Sending

    @Test func attachmentsGoWithTheMentionsStillInTheMessage() throws {
        let accepted = ["a.py", "b.py", "a.py"].map { AcceptedCompletion(file($0, 0, 0)) }
        let sent = AcceptedCompletion.attachments(accepted, in: "hi\nread @a.py, then @b.python")
        // b.py was edited into another name; a.py is attached once.
        #expect(sent.map(\.label) == ["a.py"])
        guard case .resource(let resource)? = sent.first else {
            Issue.record("expected a resource")
            return
        }
        #expect(resource.range == TextRange(
            start: TextPosition(line: 1, character: 5), end: TextPosition(line: 1, character: 10)
        ))
        // The spec: everything in `_meta` must be sent back.
        #expect(resource.meta?["kept"]?.value as? String == "yes")
        #expect(resource.uri == "file:///repo/a.py")
    }

    @Test(arguments: ["read @a.py", "@a.py.", "(see) @a.py)", "x@a.py @a.py"])
    func aMentionIsFoundAsAWord(text: String) {
        #expect(AcceptedCompletion.attachments([AcceptedCompletion(file("a.py", 0, 0))], in: text).count == 1)
    }

    @Test(arguments: ["", "@a.py/b", "x@a.py", "@a.pyc", "a.py"])
    func aMentionInsideAnotherWordIsNot(text: String) {
        #expect(AcceptedCompletion.attachments([AcceptedCompletion(file("a.py", 0, 0))], in: text).isEmpty)
    }

    // MARK: Asking

    private func completer() -> MessageCompleter {
        let completer = MessageCompleter()
        completer.pause = .zero
        completer.retryDelays = [.zero, .zero]
        return completer
    }

    @Test func aHostStillStartingIsAskedAgain() async {
        let completer = completer()
        completer.typed = typed("@|")
        var asked = 0
        await completer.refresh(triggers: triggers) { _ in
            asked += 1
            return asked < 3 ? [] : [file("a", 0, 1)]
        }
        #expect(asked == 3)
        #expect(completer.items.count == 1)
    }

    @Test func anAnswerToOldTextIsDropped() async {
        let completer = completer()
        completer.typed = typed("@|")
        await completer.refresh(triggers: triggers) { _ in
            completer.typed = typed("hello|")
            return [file("a", 0, 1)]
        }
        #expect(completer.items.isEmpty)
    }

    @Test func suggestionsStayForTheSameWordAndGoWithIt() async {
        let completer = completer()
        completer.typed = typed("@|")
        await completer.refresh(triggers: triggers) { _ in [file("a", 0, 1)] }
        completer.typed = typed("@a|")
        await completer.refresh(triggers: triggers) { _ in
            #expect(completer.items.count == 1)
            return [file("a", 0, 2), file("ab", 0, 2)]
        }
        #expect(completer.items.count == 2)
        completer.typed = typed("@a |")
        await completer.refresh(triggers: triggers) { _ in
            Issue.record("asked without a trigger")
            return []
        }
        #expect(completer.items.isEmpty)
    }

    @Test func takingOneClosesTheListAndSendsItOnce() async throws {
        let completer = completer()
        completer.typed = typed("see @|")
        await completer.refresh(triggers: triggers) { _ in [file("a.py", 4, 5)] }
        let item = try #require(completer.items.first)
        let message = try #require(completer.accept(item))
        #expect(message == typed("see @a.py |"))
        #expect(completer.items.isEmpty)
        #expect(completer.take(for: message.text).map(\.label) == ["a.py"])
        #expect(completer.take(for: message.text).isEmpty)
    }

    // MARK: Rows

    @Test func aCommandsRowSaysWhatItDoes() {
        let row = CompletionText(CompletionItem(insertText: "/review ", attachment: .simple(SimpleMessageAttachment(
            label: "/review", displayKind: "command",
            meta: ["claudeCode": AnyCodable(["command": "review", "description": "Review it\nMore", "argumentHint": "[pr]"])],
            type: .simple
        ))))
        #expect((row.title, row.hint, row.detail) == ("/review", "[pr]", "Review it"))
    }

    @Test func aFilesRowSaysWhereItIs() {
        func row(_ insert: String, _ label: String, _ kind: String) -> CompletionText {
            CompletionText(CompletionItem(insertText: insert, attachment: .resource(MessageResourceAttachment(
                label: label, displayKind: kind, uri: "file:///x", type: .resource
            ))))
        }
        #expect(row("@src/main.py ", "main.py", "document").detail == "src/main.py")
        #expect(row("@\"notes/my plan.md\" ", "my plan.md", "document").detail == "notes/my plan.md")
        // In the top folder the path is the name; it is not said twice.
        #expect(row("@README.md ", "README.md", "document").detail == nil)
        #expect(row("@src ", "src/", "directory").detail == nil)
        #expect(row("@src ", "src/", "directory").icon == "folder")
    }
}

private extension TypedMessage {
    /// "a  b" with the cursor between the spaces, as "a b" with it after.
    var withoutDoubleSpace: TypedMessage {
        TypedMessage(text: text.replacingOccurrences(of: "  ", with: " "), cursor: cursor)
    }
}
