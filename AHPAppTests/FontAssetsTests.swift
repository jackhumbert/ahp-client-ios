import Testing
import UIKit
@testable import AHPApp

/// A host's font declaration is peer data; these pin the parser's checks and
/// the range application that turns a declaration into styled text.
struct FontAssetsTests {
    private let good: [String: Any] = [
        "family": "nasin nanpa",
        "uri": "file:///fonts/nasin-nanpa-ucsur.otf",
        "contentType": "font/otf",
        "size": 178_796,
        "sha256": String(repeating: "a", count: 64),
        "ranges": ["U+F1900-U+F19BF", "U+231A"],
    ]

    @Test func aGoodDeclarationParsesWhole() {
        let parsed = FontDeclarationParser.parse(metaValue: [good])
        #expect(parsed.count == 1)
        #expect(parsed[0].family == "nasin nanpa")
        #expect(parsed[0].contentType == "font/otf")
        #expect(parsed[0].size == 178_796)
        #expect(parsed[0].sha256 == String(repeating: "a", count: 64))
        #expect(parsed[0].ranges == [0xF1900...0xF19BF, 0x231A...0x231A])
    }

    @Test func junkYieldsNothingNeverAnError() {
        #expect(FontDeclarationParser.parse(metaValue: nil).isEmpty)
        #expect(FontDeclarationParser.parse(metaValue: "nope").isEmpty)
        #expect(FontDeclarationParser.parse(metaValue: ["not-a-table"]).isEmpty)
    }

    @Test func eachCheckDropsItsOwnEntry() {
        var broken = good
        broken["contentType"] = "font/woff2"
        #expect(FontDeclarationParser.parse(metaValue: [broken]).isEmpty)
        broken = good
        broken["size"] = 5_000_000
        #expect(FontDeclarationParser.parse(metaValue: [broken]).isEmpty)
        broken = good
        broken["ranges"] = ["F1900"]
        #expect(FontDeclarationParser.parse(metaValue: [broken]).isEmpty)
        broken = good
        broken["sha256"] = "zz"
        #expect(FontDeclarationParser.parse(metaValue: [broken]).isEmpty)
        broken = good
        broken["ranges"] = ["U+F19BF-U+F1900"]
        #expect(FontDeclarationParser.parse(metaValue: [broken]).isEmpty)
    }

    @Test func rangesTakeAnyLetterCaseAndSingles() {
        #expect(FontDeclarationParser.parseRange("u+f1900") == 0xF1900...0xF1900)
        #expect(FontDeclarationParser.parseRange(" U+f1900-u+f19bf ") == 0xF1900...0xF19BF)
        #expect(FontDeclarationParser.parseRange("garbage") == nil)
        #expect(FontDeclarationParser.parseRange("U+F1900-U+F1900") == 0xF1900...0xF1900)
    }

    // ─── Applying ────────────────────────────────────────────────────────────

    /// The glyph for `pona` in the sitelen pona block, and one below the
    /// declared range: the pair shows the font lands only where declared.
    private static let covered = "\u{F1954}"
    private static let uncovered = "\u{F17FF}"

    @MainActor
    @Test func declaredRangesGetTheFontAndOthersDoNot() {
        let assets = FontAssets.shared
        let base = UIFont.systemFont(ofSize: 17)
        assets.setInstalledForTesting([(0xF1900...0xF19BF, UIFont.systemFont(ofSize: 12))])
        defer { assets.clear() }

        let text = NSMutableAttributedString(
            string: "a \(Self.covered)plain \(Self.covered)\(Self.uncovered)b",
            attributes: [.font: base]
        )
        assets.apply(to: text)

        // a(0) ' '(1) glyph(2) p l a i n(3-7) ' '(8) glyph(9) uncovered(10) b(11)
        #expect(text.string.utf16.count == 12)
        // `a ` untouched.
        #expect(text.attribute(.font, at: 0, effectiveRange: nil) as? UIFont == base)
        // The first glyph: the declared font, sized to the text around it, as
        // a run that covers only the glyph.
        var range = NSRange()
        _ = text.attribute(.font, at: 2, effectiveRange: &range)
        #expect(range == NSRange(location: 2, length: 1))
        #expect((text.attribute(.font, at: 2, effectiveRange: nil) as? UIFont)?.pointSize == 12)
        // "plain" untouched.
        #expect((text.attribute(.font, at: 3, effectiveRange: nil) as? UIFont) == base)
        // The second glyph styled; the below-range glyph and `b` untouched.
        _ = text.attribute(.font, at: 9, effectiveRange: &range)
        #expect(range == NSRange(location: 9, length: 1))
        #expect((text.attribute(.font, at: 10, effectiveRange: nil) as? UIFont) == base)
        #expect((text.attribute(.font, at: 11, effectiveRange: nil) as? UIFont) == base)
    }

    @MainActor
    @Test func anUnstyledDeclarationChangesNothing() {
        let assets = FontAssets.shared
        assets.clear()
        let text = NSMutableAttributedString(
            string: "abc \(Self.covered)", attributes: [.font: UIFont.systemFont(ofSize: 15)]
        )
        let before = text.copy() as! NSAttributedString
        assets.apply(to: text)
        #expect(text.isEqual(before))
    }

    @MainActor
    @Test func nonAdjacentGlyphsGetTheirOwnRuns() {
        let assets = FontAssets.shared
        let base = UIFont.systemFont(ofSize: 14)
        assets.setInstalledForTesting([(0xF1900...0xF19BF, UIFont.systemFont(ofSize: 11))])
        defer { assets.clear() }

        let text = NSMutableAttributedString(
            string: "\(Self.covered) \(Self.covered)", attributes: [.font: base]
        )
        assets.apply(to: text)
        var range = NSRange()
        // Glyph, plain space, glyph: the space is outside every covered
        // codepoint, so each glyph lands in a run of its own.
        _ = text.attribute(.font, at: 0, effectiveRange: &range)
        #expect(range == NSRange(location: 0, length: 1))
        #expect((text.attribute(.font, at: 1, effectiveRange: nil) as? UIFont) == base)
        _ = text.attribute(.font, at: 2, effectiveRange: &range)
        #expect(range == NSRange(location: 2, length: 1))
    }
}
