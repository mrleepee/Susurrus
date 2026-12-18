import Foundation
import Testing
@testable import SusurrusKit

/// Daily reviews 12-16 to 12-18, using the reports' real examples.
@Suite("Daily reviews 12-16 to 12-18")
struct DailyReview1216Tests {

    // MARK: - Spoken digit strings at a sentence start

    @Test("A ticket number read digit by digit opens a sentence as digits (12-16, 12-17)", arguments: [
        ("with matching test data table. One four five is good with that.",
         "with matching test data table. 145 is good with that."),
        ("it's not done, right? One one eight, we're not worried about counts",
         "it's not done, right? 118, we're not worried about counts"),
        ("One two five, sounds like it's not done. One five four. Do we need another card?",
         "125, sounds like it's not done. 154. Do we need another card?"),
        ("One eighty is the one to look at", "180 is the one to look at"),
    ])
    func sentenceStartDigits(input: String, expected: String) {
        #expect(TextNormalizer.normalize(input) == expected)
    }

    @Test("Other numbers at a sentence start stay words", arguments: [
        "One of them is a local app.",
        "Two tracks, not three.",
        "Seven thirty works for me.",
        "So that's one, two, three, four, five, right?",
        "One, three, four, nine. You're right.",
        "Twenty-five to thirty minutes.",
    ])
    func sentenceStartWordsKept(input: String) {
        #expect(TextNormalizer.normalize(input) == input)
    }

    // MARK: - Capitalised word ends

    @Test("A word whose end Qwen capitalised is lowercased (12-15, 12-16)", arguments: [
        ("whether or not we should investigate binaURAL. So.",
         "whether or not we should investigate binaural. So."),
        ("Are these global crossoVERS? Because we're not", "Are these global crossovers? Because we're not"),
    ])
    func shoutedWordEnds(input: String, expected: String) {
        #expect(TextNormalizer.normalize(input) == expected)
    }

    @Test("Mixed-case names and non-words stay", arguments: [
        "it runs on macOS and iOS",
        "store it in mongoDB or pgSQL",
        "call checkIn when it starts",
        "the fooBAR service",
    ])
    func mixedCaseKept(input: String) {
        #expect(TextNormalizer.normalize(input) == input)
    }

    // MARK: - C plus plus

    @Test("\"C plus plus\" becomes C++, not \"C plus\" (12-16)")
    func cPlusPlus() {
        #expect(TextNormalizer.normalize("go ahead and merge your reaction C plus plus UDF changes")
            == "go ahead and merge your reaction C++ UDF changes")
        #expect(TextNormalizer.normalize("it's two plus plus three") == "it's two plus plus three")
        #expect(TextNormalizer.normalize("160 plus million documents") == "160 plus million documents")
    }

    // MARK: - Percent

    @Test("Digits before \"percent\" become a percentage (12-12, 12-16)", arguments: [
        ("as it's 40 percent of the SciFinder production traffic",
         "as it's 40% of the SciFinder production traffic"),
        ("76 percent total.", "76% total."),
        ("about 2.5 per cent of them", "about 2.5% of them"),
    ])
    func digitPercent(input: String, expected: String) {
        #expect(TextNormalizer.normalize(input) == expected)
    }

    @Test("\"percent\" without digits before it stays")
    func percentWordKept() {
        #expect(TextNormalizer.normalize("what percent of them") == "what percent of them")
    }

    // MARK: - Mid-sentence capitals

    @Test("\"There's\" and \"We're\" lowercased mid-sentence (12-17)", arguments: [
        ("Sapling is one, and There's another on the phone.", "Sapling is one, and there's another on the phone."),
        ("it's great, and We're continuing to improve it.", "it's great, and we're continuing to improve it."),
    ])
    func midSentenceContractions(input: String, expected: String) {
        #expect(TextNormalizer.normalize(input) == expected)
    }

    @Test("A capitalised neighbour still marks a title: \"and There's Delta\" stays")
    func titleNeighbourKept() {
        #expect(TextNormalizer.normalize("and There's Delta.") == "and There's Delta.")
    }

    @Test("\"There's\" still starts a sentence")
    func sentenceStartContractionKept() {
        #expect(TextNormalizer.normalize("Done. There's more to do.") == "Done. There's more to do.")
    }
}
