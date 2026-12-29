import CryptoKit
import SwiftUI
import Testing
import UIKit
@testable import AHPApp

/// A host's font declaration is peer data; these pin the parser's checks and
/// the range application that turns a declaration into styled text.
@Suite(.serialized)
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
    private static let declared = UIFont(name: "Courier", size: 12)!

    @MainActor
    @Test func declaredRangesGetTheFontAndOthersDoNot() {
        let assets = FontAssets.shared
        let base = UIFont.systemFont(ofSize: 17)
        assets.setInstalledForTesting([(0xF1900...0xF19BF, Self.declared)])
        defer { assets.clear() }

        let text = NSMutableAttributedString(
            string: "a \(Self.covered)plain \(Self.covered)\(Self.uncovered)b",
            attributes: [.font: base]
        )
        assets.apply(to: text)

        // In UTF-16, where each of these glyphs is two units:
        // a(0) ' '(1) glyph(2-3) p l a i n(4-8) ' '(9) glyph(10-11)
        // uncovered(12-13) b(14)
        #expect(text.string.utf16.count == 15)
        // `a ` untouched.
        #expect(text.attribute(.font, at: 0, effectiveRange: nil) as? UIFont == base)
        // The first glyph: the declared font, sized to the text around it, as
        // a run that covers only the glyph.
        var range = NSRange()
        _ = text.attribute(.font, at: 2, effectiveRange: &range)
        #expect(range == NSRange(location: 2, length: 2))
        let styled = text.attribute(.font, at: 2, effectiveRange: nil) as? UIFont
        #expect(styled?.fontName == Self.declared.fontName)
        #expect(styled?.pointSize == 17)
        // "plain" untouched.
        #expect((text.attribute(.font, at: 4, effectiveRange: nil) as? UIFont) == base)
        // The second glyph styled; the below-range glyph and `b` untouched.
        _ = text.attribute(.font, at: 10, effectiveRange: &range)
        #expect(range == NSRange(location: 10, length: 2))
        #expect((text.attribute(.font, at: 12, effectiveRange: nil) as? UIFont) == base)
        #expect((text.attribute(.font, at: 14, effectiveRange: nil) as? UIFont) == base)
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
        assets.setInstalledForTesting([(0xF1900...0xF19BF, Self.declared)])
        defer { assets.clear() }

        let text = NSMutableAttributedString(
            string: "\(Self.covered) \(Self.covered)", attributes: [.font: base]
        )
        assets.apply(to: text)
        var range = NSRange()
        // Glyph, plain space, glyph: the space is outside every covered
        // codepoint, so each glyph lands in a run of its own.
        _ = text.attribute(.font, at: 0, effectiveRange: &range)
        #expect(range == NSRange(location: 0, length: 2))
        #expect((text.attribute(.font, at: 2, effectiveRange: nil) as? UIFont) == base)
        _ = text.attribute(.font, at: 3, effectiveRange: &range)
        #expect(range == NSRange(location: 3, length: 2))
    }

    /// Characters of several scalars before a glyph must not shift its run.
    @MainActor
    @Test func multiScalarCharactersDoNotShiftTheRun() {
        let assets = FontAssets.shared
        assets.setInstalledForTesting([(0xF1900...0xF19BF, Self.declared)])
        defer { assets.clear() }

        let before = "e\u{301}\r\n👩‍👩‍👧🇫🇷"
        let runs = assets.runs(in: before + Self.covered + Self.covered + "b")
        #expect(runs.map(\.range) == [NSRange(location: before.utf16.count, length: 4)])
    }

    /// Table cells go through SwiftUI's `Text`; styling the glyph must leave
    /// the cell's other attributes alone.
    @MainActor
    @Test func tableTextKeepsItsOtherStyling() throws {
        let assets = FontAssets.shared
        assets.setInstalledForTesting([(0xF1900...0xF19BF, Self.declared)])
        defer { assets.clear() }

        let text = MarkdownBlocksView.inline("`code` [x](https://example.com) \(Self.covered)", style: .subheadline)
        let code = try #require(text.runs.first { $0.inlinePresentationIntent?.contains(.code) == true })
        #expect(code.swiftUI.foregroundColor != nil)
        #expect(text.runs.contains { $0.link != nil })
        let glyph = try #require(text.runs.first { String(text[$0.range].characters) == Self.covered })
        #expect(glyph.swiftUI.font != nil)
    }

    // ─── Installing ──────────────────────────────────────────────────────────

    /// A font macOS has and iOS lacks, read from the Mac running the simulator.
    private static let fontPath = "/System/Library/Fonts/Supplemental/Luminari.ttf"

    @MainActor
    @Test(.enabled(if: FileManager.default.isReadableFile(atPath: fontPath)))
    func aFontInstallsAndSurvivesAReconnect() async throws {
        let assets = FontAssets()
        let data = try Data(contentsOf: URL(fileURLWithPath: Self.fontPath))
        var fetches = 0
        func sync(size: Int, sha256: String?) async {
            let declaration = FontDeclaration(
                family: "Luminari", uri: "file:///fonts/a.ttf", contentType: "font/ttf",
                size: size, sha256: sha256, ranges: [0xF1900...0xF19BF]
            )
            await assets.sync([declaration]) { uri in
                fetches += 1
                return HostFile(uri: uri, data: data, contentType: "font/ttf")
            }
        }

        await sync(size: data.count, sha256: nil)
        #expect(assets.runs(in: Self.covered).first?.font.familyName == "Luminari")
        // Again, now by digest: already on disk and already registered.
        await sync(size: data.count, sha256: SHA256.hexDigest(data))
        #expect(assets.hasDeclared)
        #expect(fetches == 1)
        // Not the bytes the host declared.
        await sync(size: data.count, sha256: String(repeating: "0", count: 64))
        #expect(!assets.hasDeclared)
        await sync(size: data.count - 1, sha256: nil)
        #expect(!assets.hasDeclared)
    }
}
