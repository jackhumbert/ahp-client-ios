import AVFoundation
import Foundation
import OSLog

/// A phrase in a reply that is spoken when tapped: a markdown link whose
/// target is the words to say, `[text](say:toki%20pona?lang=tok)`.
///
/// The words are in the target rather than taken from the link's text so the
/// two can differ: the text may be in a script no voice reads, or carry
/// emphasis. `lang` is a BCP 47 tag; without one the phone's own voice reads it.
struct SpokenPhrase: Hashable {
    static let scheme = "say"

    let text: String
    let language: String?

    static func isSpoken(_ url: URL) -> Bool {
        url.scheme?.lowercased() == scheme
    }

    /// Nil for any other link, and for one with nothing to say.
    init?(_ url: URL) {
        guard Self.isSpoken(url) else { return nil }
        // By hand, not `URLComponents`: a phrase may hold a `?` or a `/` of its
        // own, so only a trailing `?lang=` is split off.
        var rest = url.absoluteString.dropFirst(Self.scheme.count + 1)
        if rest.hasPrefix("//") { rest = rest.dropFirst(2) }
        var language: String?
        if let query = rest.range(of: "?lang=", options: .backwards) {
            language = String(rest[query.upperBound...])
            rest = rest[..<query.lowerBound]
        }
        let raw = String(rest)
        text = (raw.removingPercentEncoding ?? raw).trimmingCharacters(in: .whitespacesAndNewlines)
        self.language = language.flatMap { $0.isEmpty ? nil : $0 }
        if text.isEmpty { return nil }
    }

    // MARK: - Voices

    /// Languages iOS has no voice for, read by the closest one it has.
    /// Toki pona: Finnish has the same five plain vowels, stresses the first
    /// syllable and reads `j` as toki pona does; only its `w` leans to `v`.
    private static let standIns = ["tok": "fi"]

    /// The tag among `available` (voices' languages, such as `fi-FI`) to read
    /// `language` with: that exact tag, else the language in its usual region,
    /// else in any region.
    static func voiceLanguage(for language: String, available: Set<String>) -> String? {
        var wanted = language.replacingOccurrences(of: "_", with: "-").lowercased()
        if let base = wanted.split(separator: "-").first, let standIn = standIns[String(base)] {
            wanted = standIn
        }
        if let exact = available.first(where: { $0.lowercased() == wanted }) { return exact }

        let likely = Locale.Language(identifier: Locale.Language(identifier: wanted).maximalIdentifier)
        guard let code = likely.languageCode?.identifier.lowercased() else { return nil }
        let sameLanguage = available.filter { $0.lowercased().split(separator: "-").first.map(String.init) == code }
        if let region = likely.region?.identifier.lowercased(),
           let usual = sameLanguage.first(where: { $0.lowercased() == "\(code)-\(region)" }) {
            return usual
        }
        return sameLanguage.min()
    }
}

/// Speaks one phrase at a time, on the phone.
@MainActor
final class PhraseSpeaker: NSObject {
    static let shared = PhraseSpeaker()

    private static let log = Logger(subsystem: "AHPApp", category: "speech")

    private let synthesizer = AVSpeechSynthesizer()
    private var current: (phrase: SpokenPhrase, utterance: AVSpeechUtterance)?

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    /// Says `phrase`, cutting off any other. The phrase being said is stopped
    /// instead, so a second tap is a way to silence it.
    func toggle(_ phrase: SpokenPhrase) {
        let stopping = current?.phrase == phrase
        if current != nil {
            synthesizer.stopSpeaking(at: .immediate)
        }
        if stopping { return }

        let utterance = AVSpeechUtterance(string: phrase.text)
        if let language = phrase.language {
            let available = Set(AVSpeechSynthesisVoice.speechVoices().map(\.language))
            // By language, not by picking a voice: this gives the one the user
            // chose for it in Settings.
            utterance.voice = SpokenPhrase.voiceLanguage(for: language, available: available)
                .flatMap(AVSpeechSynthesisVoice.init(language:))
        }
        current = (phrase, utterance)
        // `.playback`, so a tap is heard with the ringer off; other audio dips
        // and comes back.
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .spokenAudio, options: .duckOthers)
            try session.setActive(true)
        } catch {
            Self.log.error("audio session: \(error)")
        }
        Self.log.debug("speaking with \(utterance.voice?.identifier ?? "the default voice", privacy: .public)")
        synthesizer.speak(utterance)
    }

    /// An utterance ended. One cut off by the next phrase is no longer
    /// `current`, and must not end the audio session under it.
    private func ended(_ id: ObjectIdentifier) {
        guard let current, ObjectIdentifier(current.utterance) == id else { return }
        self.current = nil
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
}

extension PhraseSpeaker: AVSpeechSynthesizerDelegate {
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor in self.ended(id) }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        let id = ObjectIdentifier(utterance)
        Task { @MainActor in self.ended(id) }
    }
}
