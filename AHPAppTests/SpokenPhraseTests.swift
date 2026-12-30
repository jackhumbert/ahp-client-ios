import AVFoundation
import Foundation
import Testing
import UIKit
@testable import AHPApp

@MainActor
struct SpokenPhraseTests {
    private func phrase(_ url: String) -> SpokenPhrase? {
        URL(string: url).flatMap(SpokenPhrase.init)
    }

    @Test func theTargetHoldsTheWordsAndTheLanguage() {
        #expect(phrase("say:toki%20pona?lang=tok")?.text == "toki pona")
        #expect(phrase("say:toki%20pona?lang=tok")?.language == "tok")
        #expect(phrase("say:hello")?.text == "hello")
        #expect(phrase("say:hello")?.language == nil)
        #expect(phrase("SAY://hello?lang=")?.text == "hello")
        #expect(phrase("say:%C2%BFqu%C3%A9%20tal??lang=es")?.text == "¿qué tal?")
        #expect(phrase("say:y/o?lang=es")?.text == "y/o")
    }

    @Test func otherLinksAndEmptyOnesAreNotPhrases() {
        #expect(phrase("https://example.com") == nil)
        #expect(phrase("say.md") == nil)
        #expect(phrase("say:?lang=es") == nil)
    }

    @Test func aLanguageFindsItsVoice() {
        let available: Set = ["en-AU", "en-US", "es-ES", "es-MX", "it-IT", "zh-CN", "zh-TW", "ar-001"]
        #expect(SpokenPhrase.voiceLanguage(for: "es-MX", available: available) == "es-MX")
        #expect(SpokenPhrase.voiceLanguage(for: "es", available: available) == "es-ES")
        #expect(SpokenPhrase.voiceLanguage(for: "en_us", available: available) == "en-US")
        #expect(SpokenPhrase.voiceLanguage(for: "zh-Hant", available: available) == "zh-TW")
        #expect(SpokenPhrase.voiceLanguage(for: "ar", available: available) == "ar-001")
        #expect(SpokenPhrase.voiceLanguage(for: "tok", available: available) == "it-IT")
        #expect(SpokenPhrase.voiceLanguage(for: "xx", available: available) == nil)
    }

    @Test func tokiPonaWordsBecomeIPA() {
        #expect(TokiPona.ipa("kili") == "ˈki.li")
        #expect(TokiPona.ipa("li") == "li")
        #expect(TokiPona.ipa("ante") == "ˈan.te")
        #expect(TokiPona.ipa("kijetesantakalu") == "ˈki.je.te.san.ta.ka.lu")
        #expect(TokiPona.ipa("ona") == "ˈo.na")
        #expect(TokiPona.ipa("Sonja") == "ˈson.ja")
        for other in ["hello", "kilt", "n", "pón", ""] {
            #expect(TokiPona.ipa(other) == nil, "\(other)")
        }
    }

    @Test func onlyTokiPonaPhrasesCarryPronunciations() {
        let key = NSAttributedString.Key(AVSpeechSynthesisIPANotationAttribute)
        let tok = phrase("say:mi%20moku%20e%20kili,%20Bob!?lang=tok")?.utterance()
        let said = tok?.attributedSpeechString
        #expect(said?.string == "mi moku e kili, Bob!")
        #expect(said?.attribute(key, at: 10, effectiveRange: nil) as? String == "ˈki.li")
        #expect(said?.attribute(key, at: 14, effectiveRange: nil) == nil)
        #expect(said?.attribute(key, at: 16, effectiveRange: nil) == nil)
        #expect(phrase("say:kili?lang=it")?.utterance().attributedSpeechString.attribute(key, at: 0, effectiveRange: nil) == nil)
    }

    @Test func aSpokenLinkGetsOneSpeakerInsideTheLink() {
        let text = MarkdownBlocksView.selectableInline("Say [**toki** pona](say:toki%20pona?lang=tok) now")
        #expect(text.string == "Say toki pona\u{202F}\u{FFFC} now")
        let speaker = (text.string as NSString).range(of: "\u{FFFC}").location
        #expect(text.attribute(.attachment, at: speaker, effectiveRange: nil) is NSTextAttachment)
        #expect(text.attribute(.link, at: speaker, effectiveRange: nil) as? URL
            == URL(string: "say:toki%20pona?lang=tok"))
    }

    @Test func quotingLeavesTheSpeakerOut() {
        #expect(QuoteReply.quoted("Say toki pona\u{202F}\u{FFFC} now") == "> Say toki pona now\n\n")
    }
}
