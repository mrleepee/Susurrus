import Foundation
import Testing
@testable import SusurrusKit

/// Daily reviews 12-08 to 12-15, using the reports' real examples.
@Suite("Daily reviews 12-08 to 12-15")
struct DailyReview1208Tests {

    private let corrector = TranscriptCorrector()

    private func correct(_ text: String, terms: [VocabularyEntry]) -> String {
        corrector.correct(text, vocabulary: terms, rules: []).text
    }

    // MARK: - Corrector

    @Test("A sentence end after an acronym doesn't block a name fix (12-08)")
    func sentenceEndBreaksModifier() {
        let terms = [VocabularyEntry(term: "Jayendra", category: .person)]
        #expect(correct("We moved it to L2. Jayender's team owns it.", terms: terms)
            == "We moved it to L2. Jayendra's team owns it.")
    }

    @Test("An acronym still shields the word right after it")
    func acronymModifierKept() {
        let terms = [VocabularyEntry(term: "XQuery", category: .custom)]
        #expect(correct("run the CTS query now", terms: terms) == "run the CTS query now")
    }

    @Test("An English -ly adverb is not a misspelt term (12-09)")
    func adverbNotFuzzy() {
        let terms = [VocabularyEntry(term: "Wrangler", category: .product)]
        #expect(correct("it flagged one good paper wrongly", terms: terms)
            == "it flagged one good paper wrongly")
        #expect(TranscriptCorrector.isEnglishAdverb("wrongly"))
        #expect(!TranscriptCorrector.isEnglishAdverb("wrangly"))
    }

    // MARK: - Normaliser

    @Test("Ordinal dates become digits, not \"20-fourth\" (12-09)", arguments: [
        ("just to get it straight, come in on the twenty-fourth December, leave",
         "just to get it straight, come in on the 24th December, leave"),
        ("Stay out until the thirty-first December, and then",
         "Stay out until the 31st December, and then"),
        ("on the twenty-second of May", "on the 22nd of May"),
        ("by the twenty-third", "by the 23rd"),
        ("if I came back on the twenty seventh, I could stay", "if I came back on the 27th, I could stay"),
        ("What happens if I come back on twenty fourth?", "What happens if I come back on 24th?"),
    ])
    func ordinals(input: String, expected: String) {
        #expect(TextNormalizer.normalize(input) == expected)
    }

    @Test("Numbers read digit by digit become one number (12-09 to 12-14)", arguments: [
        ("I think we don't need one seventy. It's agreed", "I think we don't need 170. It's agreed"),
        ("If I look at one one nine, I don't see", "If I look at 119, I don't see"),
        ("Explain, one five one, is this an eval", "Explain, 151, is this an eval"),
        ("maintaining the ninety days out of one eighty correctly",
         "maintaining the 90 days out of 180 correctly"),
        ("ticket one seventy five is done", "ticket 175 is done"),
    ])
    func spokenDigits(input: String, expected: String) {
        #expect(TextNormalizer.normalize(input) == expected)
    }

    @Test("Times, counts and longer digit strings stay words", arguments: [
        "about his nine thirty, ten thirty meeting",
        "we go one by one",
        "one or two of them",
        "three six nine three",
        "One five one is the ticket.",
        "Twenty-fourth of December works.",
    ])
    func digitStringsLeftAlone(input: String) {
        #expect(TextNormalizer.normalize(input) == input)
    }

    @Test("A stop before a lowercase \"i\" is a real sentence end (12-10)")
    func stopBeforeLowercaseI() {
        #expect(TextNormalizer.normalize("look at the implementation. i thought it was fine")
            == "look at the implementation. I thought it was fine")
        #expect(TextNormalizer.normalize("we checked. i'm sure") == "we checked. I'm sure")
        // Other lowercase words still lose the stray stop.
        #expect(TextNormalizer.normalize("we need. to see it") == "we need to see it")
    }

    @Test("\"As\" and \"Which\" mid-sentence are lowercased (12-10)", arguments: [
        ("it needs to be As real as possible", "it needs to be as real as possible"),
        ("the query, Which has a filter", "the query, which has a filter"),
    ])
    func asWhichLowercased(input: String, expected: String) {
        #expect(TextNormalizer.normalize(input) == expected)
    }

    // MARK: - History edits

    @Test("A History re-edit records only the user's new change (12-10)")
    func historyEditDiffsFromStoredText() {
        let manager = TranscriptionHistoryManager.createForTesting()
        let mock = RecordingLearner()
        manager.correctionManager = mock
        // The panel already turned "the mall" into "them all" and recorded it.
        manager.add("Tell them all about it", rawText: "Tell the mall about it")
        let item = manager.items()[0]
        manager.updateText(id: item.id, newText: "Tell them all about it, Rustler")

        #expect(mock.recorded.count == 1)
        #expect(mock.recorded[0].raw == "Tell them all about it")
        #expect(mock.recorded[0].edited == "Tell them all about it, Rustler")
    }

    @Test("A History re-edit updates the eval clip's reference")
    func evalReferenceFollowsEdit() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("susurrus-ref-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = EvalCaptureStore(directory: dir)
        let capture = EvalCaptureStore.Capture(
            samples: [Float](repeating: 0.1, count: WAV.sampleRate), approved: "Ask Manish.",
            raw: "ask monish", corrected: "Ask Monish.", promptTerms: [], model: "qwen3-asr-1.7b"
        )
        _ = try store.save(capture)

        #expect(try store.updateReference(from: "Ask Manish.", to: "Ask Manish, Rustler."))
        #expect(try store.corpus.readManifest().map(\.reference) == ["Ask Manish, Rustler."])
        #expect(try !store.updateReference(from: "Not there", to: "x"))
    }
}

private final class RecordingLearner: CorrectionLearning, @unchecked Sendable {
    var recorded: [(raw: String, edited: String)] = []
    func recordCorrection(raw: String, edited: String) { recorded.append((raw, edited)) }
    func relevantCorrections(for text: String, limit: Int) -> [CorrectionPair] { [] }
    func allCorrections() -> [CorrectionPair] { [] }
    func clearCorrections() {}
    func fewShotString(for text: String, limit: Int) -> String { "" }
}
