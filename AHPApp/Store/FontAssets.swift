/// Fonts a host declares for showing a script this OS has no font for.
///
/// The declaration is `InitializeResult._meta["ahp-py/fonts"]` (`ahp-py`'s
/// protocol package documents the shape): a list of font files the host serves,
/// each for the codepoint ranges it names. The app downloads the file with the
/// same `resourceRead` machinery content images use, verifies its hash, and
/// registers it **in this process only** — a host-contributed font never
/// becomes a system font, and is applied only to the ranges it was declared
/// for, so a broken or malicious font can never restyle ordinary text.
///
/// Upstream's SDK drops `InitializeResult.meta` on the floor (`HostRuntime`
/// keeps only the typed fields on `HostHandle`), so `AHPConnection` reads it
/// off the handshake reply as it arrives — see the record in
/// `docs/deferred-upstream.md`.

import CoreText
import CryptoKit
import Foundation
import SwiftUI
import UIKit

// MARK: - Declaration

/// One `FontDeclaration`. Parsing is tolerant by design — the value is peer
/// data, so junk is dropped, never raised.
struct FontDeclaration: Equatable {
    /// The family the font file must hold.
    var family: String
    /// A `file:` URI this host serves — fetched with `resourceRead`.
    var uri: String
    var contentType: String
    /// Bytes, as the host hashed them; the fetch is checked against it.
    var size: Int
    /// Lowercase hex digest of the file, when the host hashed one.
    var sha256: String?
    /// Closed codepoint ranges the font is for, parsed. Empty means the host
    /// declared no automatic application ranges.
    var ranges: [ClosedRange<Int>]
}

enum FontDeclarationParser {
    /// Where a host puts its declarations: the `initialize` result's `_meta`,
    /// and in a gateway's case the root state's too.
    static let metaKey = "ahp-py/fonts"
    static let allowedContentTypes: Set<String> = ["font/otf", "font/ttf", "font/collection"]
    static let maxBytes = 4 * 1024 * 1024

    /// `U+F1900-U+F19BF` or a single `U+F1900`, any letter case.
    static func parseRange(_ raw: String) -> ClosedRange<Int>? {
        let text = raw.trimmingCharacters(in: .whitespaces).uppercased()
        let parts = text.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard (1...2).contains(parts.count) else { return nil }
        guard parts.allSatisfy({ $0.hasPrefix("U+") }) else { return nil }
        guard let start = Int(parts[0].dropFirst(2), radix: 16), start > 0 else { return nil }
        let end: Int? = parts.count == 2 ? Int(parts[1].dropFirst(2), radix: 16)
                                         : start
        guard let end, start <= end else { return nil }
        return start...end
    }

    /// The declarations in an `_meta["ahp-py/fonts"]` value; whatever fails a
    /// check is skipped.
    static func parse(metaValue: Any?) -> [FontDeclaration] {
        guard let list = metaValue as? [[String: Any]] else { return [] }
        return list.compactMap { entry in
            guard let family = entry["family"] as? String, !family.isEmpty,
                  let uri = entry["uri"] as? String, !uri.isEmpty,
                  let contentType = entry["contentType"] as? String,
                  allowedContentTypes.contains(contentType),
                  let size = entry["size"] as? Int, 0 < size, size <= maxBytes
            else { return nil }
            var ranges: [ClosedRange<Int>] = []
            for raw in (entry["ranges"] as? [String]) ?? [] {
                guard let parsed = parseRange(raw) else { return nil }
                ranges.append(parsed)
            }
            let sha256 = entry["sha256"] as? String
            if let sha256, sha256.count != 64 || !sha256.allSatisfy({ $0.isHexDigit }) {
                return nil
            }
            return FontDeclaration(
                family: family, uri: uri, contentType: contentType, size: size,
                sha256: sha256?.lowercased(), ranges: ranges
            )
        }
    }
}

// MARK: - The store

@MainActor
@Observable
final class FontAssets {
    /// Shared because text views reach for it at draw time; threading the
    /// store through every view initializer would buy nothing. Observable, so
    /// text already on screen redraws when a font arrives after it.
    static let shared = FontAssets()

    /// One downloaded-and-registered font.
    private struct Installed {
        var font: UIFont
        var ranges: [ClosedRange<Int>]

        func covers(_ character: Character) -> Bool {
            guard let scalar = character.unicodeScalars.first else { return false }
            return ranges.contains { $0.contains(Int(scalar.value)) }
        }
    }

    /// In declaration order; the first range a codepoint falls into wins.
    private var installed: [Installed] = []

    /// Whether there is any font to apply, for the views' quick exit.
    var hasDeclared: Bool { !installed.isEmpty }

    #if DEBUG
    /// A test's hand: installed fonts without touching CoreText. Never set by
    /// the app.
    func setInstalledForTesting(_ fonts: [(ClosedRange<Int>, UIFont)]) {
        installed = fonts.map { Installed(font: $0.1, ranges: [$0.0]) }
    }
    #endif

    func clear() {
        guard hasDeclared else { return }
        installed = []
    }

    /// Fetch, verify and register each declaration, replacing the whole set (a
    /// reconnect's declaration is the truth). A font that fails its checks is
    /// skipped and the rest go on: one missing file costs one script, not the
    /// connection. A cancelled sync (the app moved to another host) installs
    /// nothing.
    func sync(
        _ declarations: [FontDeclaration],
        fetch: (String) async throws -> HostFile
    ) async {
        var next: [Installed] = []
        for declaration in declarations {
            do {
                next.append(try await install(declaration, fetch: fetch))
            } catch {
                print("[AHP] font \(declaration.family) not installed: \(error)")
            }
        }
        guard !Task.isCancelled else { return }
        installed = next
    }

    private func install(
        _ declaration: FontDeclaration,
        fetch: (String) async throws -> HostFile
    ) async throws -> Installed {
        let file = try await verifiedFile(for: declaration, fetch: fetch)

        var registrationError: Unmanaged<CFError>?
        if !CTFontManagerRegisterFontsForURL(file as CFURL, .process, &registrationError) {
            let error = registrationError?.takeRetainedValue()
            // Every reconnect registers the same file again.
            guard let error, CFErrorGetCode(error) == CTFontManagerError.alreadyRegistered.rawValue else {
                throw error ?? CocoaError(.fileReadUnknown)
            }
        }
        let descriptors = CTFontManagerCreateFontDescriptorsFromURL(file as CFURL) as? [CTFontDescriptor] ?? []
        guard let descriptor = descriptors.first(where: {
            CTFontDescriptorCopyAttribute($0, kCTFontFamilyNameAttribute) as? String == declaration.family
        }) else {
            print("[AHP] the file for font \(declaration.family) holds no family of that name")
            throw CocoaError(.fileReadCorruptFile)
        }
        let font = CTFontCreateWithFontDescriptor(descriptor, UIFont.smallSystemFontSize, nil) as UIFont
        return Installed(font: font, ranges: declaration.ranges)
    }

    /// The font's file on disk, downloaded unless an earlier run already did.
    /// It is named by its content's digest, never by anything the host chose:
    /// a changed file is a different file, two hosts serving the same font
    /// share one, and no declaration can name a path outside the folder.
    private func verifiedFile(
        for declaration: FontDeclaration,
        fetch: (String) async throws -> HostFile
    ) async throws -> URL {
        let directory = try Self.fontsDirectory()
        if let sha256 = declaration.sha256 {
            let file = directory.appendingPathComponent(sha256)
            if let data = try? Data(contentsOf: file), SHA256.hexDigest(data) == sha256 {
                return file
            }
        }
        let data = try await fetch(declaration.uri).data
        let digest = SHA256.hexDigest(data)
        guard data.count == declaration.size, declaration.sha256 ?? digest == digest else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let file = directory.appendingPathComponent(digest)
        try data.write(to: file, options: .atomic)
        return file
    }

    private static func fontsDirectory() throws -> URL {
        let support = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: true
        )
        let fonts = support.appendingPathComponent("declared-fonts", isDirectory: true)
        try FileManager.default.createDirectory(at: fonts, withIntermediateDirectories: true)
        return fonts
    }

    // MARK: - Applying

    /// The stretches of `text` a declared font covers, in UTF-16 offsets, each
    /// with its font. Walks whole characters, so a joiner or variation
    /// selector stays in the run its base glyph is in.
    func runs(in text: String) -> [(range: NSRange, font: UIFont)] {
        guard hasDeclared else { return [] }
        var runs: [(range: NSRange, font: UIFont)] = []
        var current: Installed?
        var start = 0
        var offset = 0
        for character in text {
            // Consecutive covered characters share the font (a sitelen pona
            // line is a run of them).
            if current?.covers(character) != true {
                if let current {
                    runs.append((NSRange(location: start, length: offset - start), current.font))
                }
                current = installed.first { $0.covers(character) }
                start = offset
            }
            offset += character.utf16.count
        }
        if let current {
            runs.append((NSRange(location: start, length: offset - start), current.font))
        }
        return runs
    }

    /// Sets the declared font on every character that falls into a declared
    /// range, sized to the text around it.
    func apply(to attributes: NSMutableAttributedString) {
        for (range, font) in runs(in: attributes.string) {
            let around = attributes.attribute(.font, at: range.location, effectiveRange: nil) as? UIFont
            let size = around?.pointSize ?? UIFont.preferredFont(forTextStyle: .body).pointSize
            attributes.addAttribute(.font, value: font.withSize(size), range: range)
        }
    }

    /// The same for the text SwiftUI's `Text` draws, at `size`.
    func apply(to text: inout AttributedString, size: CGFloat) {
        for (range, font) in runs(in: String(text.characters)) {
            guard let range = Range<AttributedString.Index>(range, in: text) else { continue }
            text[range].font = Font(font.withSize(size) as CTFont)
            // `Text` swaps a code span's font for a monospaced one, which would
            // lack the glyphs again.
            text[range].inlinePresentationIntent?.remove(.code)
        }
    }
}

extension SHA256 {
    /// Lowercase hex of the SHA-256 of *data*.
    static func hexDigest(_ data: Data) -> String {
        hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
