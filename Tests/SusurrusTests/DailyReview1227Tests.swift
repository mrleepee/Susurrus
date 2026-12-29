import Foundation
import Testing
@testable import SusurrusKit

/// Daily reviews 12-27 to 12-29, using the reports' real examples.
@Suite("Daily reviews 12-27 to 12-29")
struct DailyReview1227Tests {
    private func correct(_ text: String, terms: [String], rules: [(String, String)] = []) -> String {
        TranscriptCorrector().correct(
            text,
            vocabulary: terms.map { VocabularyEntry(term: $0, category: .custom) },
            rules: rules.map { CorrectionRule(match: $0.0, replacement: $0.1) }
        ).text
    }

    @Test("\"E letter\" is not El Tarter (12-29)", arguments: [
        "I think we can ignore the I N E letter.",
        "the E letter",
    ])
    func eLetter(input: String) {
        #expect(correct(input, terms: ["El Tarter"]) == input)
    }

    @Test("Misheard El Tarter is still corrected", arguments: ["El Tatar", "El Tartar"])
    func elTarter(heard: String) {
        #expect(correct("skiing in \(heard) today", terms: ["El Tarter"]) == "skiing in El Tarter today")
    }

    @Test("The data fixes that go with these reviews do what they should")
    func dataFixes() {
        let rules = [("three d", "3D"), ("two d", "2D"), ("i n e", "INE"), ("cocoro", "Kokoro")]
        let terms = ["Dawnlight", "Kokoro", "El Tarter"]
        func run(_ s: String) -> String { correct(TextNormalizer.normalize(s), terms: terms, rules: rules) }
        #expect(run("turn that into a three D rendered head") == "turn that into a 3D rendered head")
        #expect(run("Three D is a two D icon") == "3D is a 2D icon")
        #expect(run("a question about dawn light. Do") == "a question about Dawnlight. Do")
        #expect(run("ignore the I N E letter") == "ignore the INE letter")
        #expect(run("a song in E minor") == "a song in E minor")
        #expect(run("using Cocoro in another") == "using Kokoro in another")
    }

    @Test("Odd apostrophes between letters become straight (12-27)", arguments: [
        ("with a Pixel. Let´s add", "with a Pixel. Let's add"),
        ("gain anything. Let’s make it", "gain anything. Let's make it"),
        ("don’’t", "don't"),
        ("the café is ‘open’ now", "the café is ‘open’ now"),
    ])
    func apostrophes(input: String, expected: String) {
        #expect(TextNormalizer.normalize(input) == expected)
    }

    @Test("\"is is\" collapses when it is a stutter", arguments: [
        ("One of the ideas here is is that it's always something", "One of the ideas here is that it's always something"),
        ("6 euros is is way too low", "6 euros is way too low"),
        ("I think my idea is is good", "I think my idea is good"),
    ])
    func doubledIs(input: String, expected: String) {
        #expect(TextNormalizer.normalize(input) == expected)
    }

    @Test("\"is is\" stays where it is normal English", arguments: [
        "what it is is a problem",
        "What the problem is is unclear",
        "The way it is is fine",
        "all there is is this",
        "I don't know how the plan is is relevant",
        "is is a verb",
    ])
    func legitimateIs(input: String) {
        #expect(TextNormalizer.normalize(input) == input)
    }
}
