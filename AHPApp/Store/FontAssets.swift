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
/// keeps only the typed fields on `HostHandle`), so `AppStore` re-reads the
/// result with a direct `initialize` request on the live connection — see
/// `AHPConnection.initializeMeta()` and the record in
/// `docs/deferred-upstream.md`.

import CoreText
import CryptoKit
import Foundation
import UIKit

// MARK: - Declaration

/// One `FontDeclaration`. Parsing is tolerant by design — the value is peer
/// data, so junk is dropped, never raised.
struct FontDeclaration: Equatable {
    /// The family the font registers under; glyphs are resolved with
    /// `UIFont(name: family)` after registration.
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
final class FontAssets {
    /// Shared because text views reach for it at draw time; threading the
    /// store through every view initializer would buy nothing.
    static let shared = FontAssets()

    /// One downloaded-and-registered font.
    private struct Installed {
        var font: UIFont
        var ranges: [ClosedRange<Int>]

        func covers(_ codepoint: UInt32) -> Bool {
            ranges.contains { $0.contains(Int(codepoint)) }
        }
    }

    /// In declaration order; the first range a codepoint falls into wins.
    private var installed: [Installed] = []
    /// Digests fetched and written this process, so a reconnect skips the
    /// download (registration happens either way; fonts don't survive the
    /// process, the fetched file does).
    private var onDisk: Set<String> = []
    /// Files fetched during this session, for the views' quick exit.
    private(set) var hasDeclared = false

    #if DEBUG
    /// A test's hand: installed fonts without touching CoreText. Never set by
    /// the app.
    func setInstalledForTesting(_ fonts: [(ClosedRange<Int>, UIFont)]) {
        installed = fonts.map { Installed(font: $0.1, ranges: [$0.0]) }
        hasDeclared = !installed.isEmpty
    }
    #endif

    func clear() {
        installed = []
        onDisk = []
        hasDeclared = false
    }

    /// Fetch, verify and register each declaration, replacing the whole set (a
    /// reconnect's declaration is the truth). A font that fails its checks is
    /// skipped and the rest go on: one missing file costs one script, not the
    /// connection.
    func sync(
        _ declarations: [FontDeclaration],
        fetch: (String) async throws -> HostFile
    ) async {
        var next: [Installed] = []
        var fetched = onDisk
        for declaration in declarations {
            do {
                next.append(try await install(declaration, fetch: fetch, fetched: &fetched))
            } catch {
                print("[AHP] font \(declaration.family) not installed: \(error)")
            }
        }
        installed = next
        onDisk = fetched
        hasDeclared = !installed.isEmpty
    }

    private func install(
        _ declaration: FontDeclaration,
        fetch: (String) async throws -> HostFile,
        fetched: inout Set<String>
    ) async throws -> Installed {
        let suffix: String = switch declaration.contentType {
        case "font/ttf": "ttf"
        case "font/collection": "ttc"
        default: "otf"
        }
        let directory = try Self.fontsDirectory()
        // The digest names the file, so two hosts serving the same font share
        // one download and a changed file is a different file.
        let name = declaration.sha256 ?? "\(declaration.family).\(suffix)"
        let file = directory.appendingPathComponent(name)
        if declaration.sha256 != nil, fetched.contains(name),
           (try? file.checkResourceIsReadable()) == true {
            // Already fetched and verified this session; registration is all
        } else {
            let downloaded = try await fetch(declaration.uri)
            let data = downloaded.data
            guard !data.isEmpty else { throw CocoaError(.fileReadUnknown) }
            if let sha256 = declaration.sha256 {
                guard SHA256.hexDigest(data) == sha256 else {
                    throw CocoaError(.fileReadCorruptFile)
                }
            }
            try data.write(to: file, options: .atomic)
            fetched.insert(name)
        }

        var registrationError: Unmanaged<CFError>?
        guard CTFontManagerRegisterFontURLs(
            [file as CFURL], .process, true, &registrationError
        ) == .success else {
            throw registrationError?.takeRetainedValue() ?? CocoaError(.fileReadUnknown)
        }
        guard let font = UIFont(name: declaration.family, size: UIFont.smallSystemFontSize) else {
            print("[AHP] font \(declaration.family) registered, but not by that family name")
            throw CocoaError(.fileReadUnknown)
        }
        return Installed(font: font, ranges: declaration.ranges)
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

    /// Sets the declared font on every character that falls into a declared
    /// range, sized to the text around it. The host declared nothing: a nil
    /// check, which is the common case.
    func apply(to attributes: NSMutableAttributedString) {
        guard hasDeclared else { return }
        let text = attributes.string
        var index = text.startIndex
        var utf16 = 0
        while index < text.endIndex {
            let scalar = text[index].unicodeScalars.first
            let width = scalar.map { $0.value > 0xFFFF ? 2 : 1 } ?? 1
            if let match = scalar.flatMap({ firstInstalled(for: $0.value) }) {
                // Consecutive covered scalars share the font (a sitelen pona
                // line is a run of them).
                var end = index
                var length = 0
                while end < text.endIndex,
                      let value = text[end].unicodeScalars.first?.value,
                      match.covers(value) {
                    length += value > 0xFFFF ? 2 : 1
                    end = text.index(after: end)
                }
                let range = NSRange(location: utf16, length: length)
                let around = attributes.attribute(.font, at: range.location, effectiveRange: nil) as? UIFont
                let size = around?.pointSize
                    ?? UIFont.preferredFont(forTextStyle: .body).pointSize
                attributes.addAttribute(.font, value: match.font.withSize(size), range: range)
                index = end
                utf16 += length
                continue
            }
            index = text.index(after: index)
            utf16 += width
        }
    }

    private func firstInstalled(for codepoint: UInt32) -> Installed? {
        installed.first { $0.covers(codepoint) }
    }
}

extension SHA256 {
    /// Lowercase hex of the SHA-256 of *data*.
    static func hexDigest(_ data: Data) -> String {
        digest(data: Array(data)).map { String(format: "%02x", $0) }.joined()
    }
}
