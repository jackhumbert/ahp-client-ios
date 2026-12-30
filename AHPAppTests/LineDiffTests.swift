import Foundation
import Testing
@testable import AHPApp

struct LineDiffTests {
    private func numbered(_ range: ClosedRange<Int>) -> [String] { range.map { "line \($0)" } }

    /// The diff as `diff -u` marks it, hunks separated by "…n".
    private func drawn(_ diff: LineDiff) -> [String] {
        diff.hunks.flatMap { hunk in
            (hunk.skipped > 0 ? ["…\(hunk.skipped)"] : []) + hunk.rows.map {
                switch $0.kind {
                case .context: " " + $0.text
                case .added: "+" + $0.text
                case .removed: "-" + $0.text
                }
            }
        } + (diff.skippedAtEnd > 0 ? ["…\(diff.skippedAtEnd)"] : [])
    }

    @Test func aChangedLineShowsBothVersionsWithContext() {
        let before = numbered(1...10)
        var after = before
        after[4] = "changed"
        let diff = LineDiff(before: before.joined(separator: "\n"), after: after.joined(separator: "\n"))
        #expect(drawn(diff) == [
            "…1", " line 2", " line 3", " line 4", "-line 5", "+changed", " line 6", " line 7", " line 8", "…2",
        ])
        #expect(diff.added == 1)
        #expect(diff.removed == 1)
        #expect(diff.hunks[0].rows[3].oldNumber == 5)
        #expect(diff.hunks[0].rows[4].newNumber == 5)
    }

    @Test func farChangesAreSeparateHunksAndNearOnesShareOne() {
        let before = numbered(1...40)
        var far = before
        far[2] = "a"
        far[30] = "b"
        #expect(LineDiff(before: before.joined(separator: "\n"), after: far.joined(separator: "\n")).hunks.count == 2)
        // Six unchanged lines between: their context touches, so one hunk.
        var near = before
        near[10] = "a"
        near[17] = "b"
        #expect(LineDiff(before: before.joined(separator: "\n"), after: near.joined(separator: "\n")).hunks.count == 1)
        near = before
        near[10] = "a"
        near[18] = "b"
        let apart = LineDiff(before: before.joined(separator: "\n"), after: near.joined(separator: "\n"))
        #expect(apart.hunks.map(\.skipped) == [7, 1])
    }

    @Test func aNewFileIsAllAddedAndADeletedOneAllRemoved() {
        #expect(drawn(LineDiff(before: "", after: "a\nb\n")) == ["+a", "+b"])
        #expect(drawn(LineDiff(before: "a\nb\n", after: "")) == ["-a", "-b"])
        #expect(LineDiff(before: "", after: "").hunks.isEmpty)
    }

    @Test func windowsLineEndingsAreLineEndings() {
        #expect(LineDiff.lines("a\r\nb\r\n") == ["a", "b"])
        #expect(drawn(LineDiff(before: "a\r\nb\r\n", after: "a\r\nc\r\n")) == [" a", "-b", "+c"])
    }

    @Test func pastTheLimitTheChangedStretchIsShownWhole() {
        let before = ["same"] + numbered(1...20) + ["end"]
        let after = ["same"] + (1...20).map { "other \($0)" } + ["end"]
        let diff = LineDiff(before: before.joined(separator: "\n"), after: after.joined(separator: "\n"), searchLimit: 5)
        #expect(diff.removed == 20)
        #expect(diff.added == 20)
    }

    /// Whatever the texts, the rows must rebuild both of them, and be as short
    /// as the standard library's edit script.
    @Test func randomEditsRebuildBothVersionsWithTheFewestChanges() {
        var random = SeededGenerator(state: 42)
        for _ in 0..<400 {
            let before = (0..<Int.random(in: 0...30, using: &random)).map { _ in String(Int.random(in: 0...6, using: &random)) }
            let after = (0..<Int.random(in: 0...30, using: &random)).map { _ in String(Int.random(in: 0...6, using: &random)) }
            let diff = LineDiff(
                before: before.map { $0 + "\n" }.joined(), after: after.map { $0 + "\n" }.joined(), context: 100
            )
            let rows = diff.hunks.flatMap(\.rows)
            if before != after {
                #expect(rows.filter { $0.kind != .added }.map(\.text) == before)
                #expect(rows.filter { $0.kind != .removed }.map(\.text) == after)
            }
            #expect(diff.added + diff.removed == after.difference(from: before).count)
        }
    }

    @Test func aLargeFileWithAFewEditsIsQuick() {
        let before = numbered(1...50_000)
        var after = before
        after[10] = "a"
        after[49_000] = "b"
        let clock = ContinuousClock()
        var diff: LineDiff?
        let took = clock.measure {
            diff = LineDiff(before: before.joined(separator: "\n"), after: after.joined(separator: "\n"))
        }
        #expect(diff?.added == 2)
        #expect(took < .seconds(10))
    }
}

private struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return state ^ (state >> 31)
    }
}
