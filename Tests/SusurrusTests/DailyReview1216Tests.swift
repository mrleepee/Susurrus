import Foundation
import Testing
@testable import SusurrusKit

/// Daily reviews 12-16 to 12-22, using the reports' real examples.
@Suite("Daily reviews 12-16 to 12-22")
struct DailyReview1216Tests {

    @Test("Digit strings convert at a sentence start (12-16, 12-17)", arguments: [
        ("One four five is good with that", "145 is good with that"),
        ("One one eight is the ticket", "118 is the ticket"),
        ("Yes. One two five is next", "Yes. 125 is next"),
    ])
    func sentenceStartDigits(input: String, expected: String) {
        #expect(TextNormalizer.normalize(input) == expected)
    }

    @Test("Words at a sentence start stay words", arguments: [
        "One of them is good",
        "Seven thirty works for me",
        "Twenty-five to thirty minutes",
    ])
    func sentenceStartWords(input: String) {
        #expect(TextNormalizer.normalize(input) == input)
    }

    @Test("C plus plus becomes C++ (12-16)")
    func cPlusPlus() {
        #expect(TextNormalizer.normalize("the reaction C plus plus UDF") == "the reaction C++ UDF")
        #expect(TextNormalizer.normalize("we like c plus plus a lot") == "we like C++ a lot")
        #expect(TextNormalizer.normalize("add one plus two") == "add one plus two")
    }

    @Test("Capitals ending a lower-case word are lower-cased (12-15, 12-16)", arguments: [
        ("a binaURAL beat", "a binaural beat"),
        ("the crossoVERS are fine", "the crossovers are fine"),
        ("works on macOS and iOS", "works on macOS and iOS"),
        ("use webRTC and restAPI", "use webRTC and restAPI"),
        ("a checkIn and nodeJS", "a checkIn and nodeJS"),
    ])
    func mixedCase(input: String, expected: String) {
        #expect(TextNormalizer.normalize(input) == expected)
    }

    @Test("A comma glued to the next word gets a space (12-19)", arguments: [
        ("I have to test it,And then", "I have to test it, and then"),
        ("worth 1,000 dollars", "worth 1,000 dollars"),
    ])
    func gluedComma(input: String, expected: String) {
        #expect(TextNormalizer.normalize(input) == expected)
    }

    @Test("A Qwen context echo is caught (12-17)")
    func contextEcho() {
        let terms = ["Denia", "Council", "Michael", "Pollington", "Bankinter", "Datavid"]
        let echo = "Denia, Council, Michael, Pollington, Bankinter, Datavid"
        #expect(Qwen3OutputGuard.problem(text: echo, terms: terms, previewText: "", audioSeconds: 26) == .contextEcho)
        let real = "We met Michael, Pollington, and the council, then left for the hotel"
        #expect(Qwen3OutputGuard.problem(text: real, terms: terms, previewText: "", audioSeconds: 26) == nil)
    }

    @Test("A truncated long decode is caught (12-18)")
    func shortOutput() {
        let preview = String(repeating: "word ", count: 176) // 880 chars
        #expect(Qwen3OutputGuard.problem(text: "Also, I don", terms: [], previewText: preview, audioSeconds: 140) == .shortOutput)
        #expect(Qwen3OutputGuard.problem(text: String(repeating: "word ", count: 150), terms: [], previewText: preview, audioSeconds: 140) == nil)
        #expect(Qwen3OutputGuard.problem(text: "Hi", terms: [], previewText: "Hi there", audioSeconds: 3) == nil)
    }
}

