import Foundation

/// The lines that differ between two versions of a text, with a little
/// unchanged context around them: what a unified diff shows.
///
/// Hosts send a file edit as its two whole versions (`FileEdit.before` and
/// `.after`), never as a patch, so the app works the difference out itself.
nonisolated struct LineDiff: Equatable, Sendable {
    struct Row: Equatable, Sendable {
        enum Kind: Sendable { case context, added, removed }
        let kind: Kind
        /// 1-based line number in each version; nil on the side that lacks it.
        let oldNumber: Int?
        let newNumber: Int?
        let text: String
    }

    /// Consecutive rows, and how many unchanged lines were left out before them.
    struct Hunk: Equatable, Sendable {
        let skipped: Int
        let rows: [Row]
    }

    let hunks: [Hunk]
    /// Unchanged lines left out after the last hunk.
    let skippedAtEnd: Int
    let added: Int
    let removed: Int

    /// Past this many differing lines the shortest edit is not searched for:
    /// the search's cost grows with the square of the difference. The changed
    /// stretch is then shown as removed and added whole, which is still true,
    /// only less tidy.
    static let searchLimit = 1_500

    init(before: String, after: String, context: Int = 3, searchLimit: Int = Self.searchLimit) {
        let old = Self.lines(before)
        let new = Self.lines(after)
        let (removedLines, addedLines) = Self.changes(old, new, limit: searchLimit)

        var rows: [Row] = []
        rows.reserveCapacity(max(old.count, new.count))
        var i = 0, j = 0
        while i < old.count || j < new.count {
            if i < old.count, removedLines[i] {
                rows.append(Row(kind: .removed, oldNumber: i + 1, newNumber: nil, text: old[i]))
                i += 1
            } else if j < new.count, addedLines[j] {
                rows.append(Row(kind: .added, oldNumber: nil, newNumber: j + 1, text: new[j]))
                j += 1
            } else {
                rows.append(Row(kind: .context, oldNumber: i + 1, newNumber: j + 1, text: new[j]))
                i += 1
                j += 1
            }
        }

        var hunks: [Hunk] = []
        var shownUpTo = 0
        var index = 0
        while let first = rows[index...].firstIndex(where: { $0.kind != .context }) {
            let start = max(shownUpTo, first - context)
            // Changes whose context would touch share one hunk.
            var last = first
            var next = first + 1
            while next < rows.count, next - last <= 2 * context + 1 {
                if rows[next].kind != .context { last = next }
                next += 1
            }
            let end = min(rows.count, last + context + 1)
            hunks.append(Hunk(skipped: start - shownUpTo, rows: Array(rows[start..<end])))
            shownUpTo = end
            index = end
        }
        self.hunks = hunks
        self.skippedAtEnd = rows.count - shownUpTo
        self.added = addedLines.count(where: \.self)
        self.removed = removedLines.count(where: \.self)
    }

    /// The lines of `text`. A final newline ends the last line rather than
    /// starting an empty one, and `\r\n` (one Character in Swift) counts as a
    /// line ending like `\n`.
    static func lines(_ text: String) -> [String] {
        var lines = text.split(omittingEmptySubsequences: false) { $0 == "\n" || $0 == "\r\n" }.map(String.init)
        if lines.last == "" { lines.removeLast() }
        return lines
    }

    /// Which lines of `old` were removed and which of `new` were added.
    private static func changes(_ old: [String], _ new: [String], limit: Int) -> (removed: [Bool], added: [Bool]) {
        var removed = [Bool](repeating: false, count: old.count)
        var added = [Bool](repeating: false, count: new.count)

        // Most edits touch a small part of a file; only that part is compared.
        var start = 0
        while start < old.count, start < new.count, old[start] == new[start] { start += 1 }
        var oldEnd = old.count, newEnd = new.count
        while oldEnd > start, newEnd > start, old[oldEnd - 1] == new[newEnd - 1] {
            oldEnd -= 1
            newEnd -= 1
        }

        // Numbers compare faster than strings.
        var ids: [String: Int] = [:]
        func id(_ line: String) -> Int {
            if let known = ids[line] { return known }
            ids[line] = ids.count
            return ids.count - 1
        }
        let a = old[start..<oldEnd].map(id)
        let b = new[start..<newEnd].map(id)

        if let edits = shortestEdit(a, b, limit: limit) {
            for index in edits.removed { removed[start + index] = true }
            for index in edits.added { added[start + index] = true }
        } else {
            for index in start..<oldEnd { removed[index] = true }
            for index in start..<newEnd { added[index] = true }
        }
        return (removed, added)
    }

    /// Myers' O(ND) shortest edit script, or nil when it takes more than
    /// `limit` edits.
    private static func shortestEdit(_ a: [Int], _ b: [Int], limit: Int) -> (removed: [Int], added: [Int])? {
        let n = a.count, m = b.count
        let most = min(n + m, limit)
        let origin = most + 1
        // `furthest[origin + k]`: how far into `a` the best path on diagonal k got.
        var furthest = [Int](repeating: 0, count: 2 * most + 3)
        // For each step, the previous step's diagonals -d-1...d+1.
        var trace: [[Int]] = []

        for d in 0...most {
            trace.append(Array(furthest[(origin - min(d, most) - 1)...(origin + min(d, most) + 1)]))
            for k in stride(from: -d, through: d, by: 2) {
                let down = k == -d || (k != d && furthest[origin + k - 1] < furthest[origin + k + 1])
                var x = down ? furthest[origin + k + 1] : furthest[origin + k - 1] + 1
                var y = x - k
                while x < n, y < m, a[x] == b[y] {
                    x += 1
                    y += 1
                }
                furthest[origin + k] = x
                if x >= n, y >= m { return backtrack(trace, n: n, m: m) }
            }
        }
        return nil
    }

    private static func backtrack(_ trace: [[Int]], n: Int, m: Int) -> (removed: [Int], added: [Int]) {
        var removed: [Int] = [], added: [Int] = []
        var x = n, y = m
        for d in stride(from: trace.count - 1, to: 0, by: -1) {
            let previous = trace[d]
            let origin = d + 1
            let k = x - y
            let down = k == -d || (k != d && previous[origin + k - 1] < previous[origin + k + 1])
            let previousK = down ? k + 1 : k - 1
            x = previous[origin + previousK]
            y = x - previousK
            if down { added.append(y) } else { removed.append(x) }
        }
        return (removed, added)
    }
}
