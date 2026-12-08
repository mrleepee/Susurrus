import Foundation
import Testing
@testable import SusurrusKit

@Suite("TextNormalizer Tests")
struct TextNormalizerTests {

    @Test("UK and US are written one way", arguments: [
        ("moving to the U.K. next year", "moving to the UK next year"),
        ("moving to the U K. next year", "moving to the UK next year"),
        ("the U. K. and the U.S. differ", "the UK and the US differ"),
        ("I live in the U.K.", "I live in the UK."),
        ("back to the U K. Then home", "back to the UK. Then home"),
        ("the U S market", "the US market"),
    ])
    func abbreviations(input: String, expected: String) {
        #expect(TextNormalizer.normalize(input) == expected)
    }

    @Test("Other text is untouched", arguments: [
        "the UK and the US",
        "plug in the USB stick",
        "U.S.A. is longer",
        "let us know",
        "a U-turn",
        "Ahmed U Khan",
    ])
    func untouched(input: String) {
        #expect(TextNormalizer.normalize(input) == input)
    }

    @Test("Qwen's slips are fixed", arguments: [
        ("we应该put it all together", "we put it all together"),
        ("I don''t want that", "I don't want that"),
        ("we haven' t seen it", "we haven't seen it"),
        ("I don'. T know", "I don't know"),
        ("we don' need it", "we don't need it"),
        ("It'S fine", "It's fine"),
        ("the run,s and the buildin.g", "the runs and the building"),
        ("there,'s a problem", "there's a problem"),
        ("I, don't think so", "I don't think so"),
        ("I'd, like that", "I'd like that"),
        ("we need to be. published soon", "we need to be published soon"),
        ("Done. . Next", "Done. Next"),
        ("then i said no", "then I said no"),
        ("we have Our data", "we have our data"),
        ("I Can do it", "I can do it"),
        ("if it's pinned, It doesn't move", "if it's pinned, it doesn't move"),
        ("I I should go", "I should go"),
        ("we must we must win", "we must win"),
        ("Push master master now", "Push master now"),
        ("this andI said so", "this and I said so"),
        ("I don'tthink so", "I don't think so"),
        ("we don't have the budget, but. I do want it", "we don't have the budget, but I do want it"),
        ("edit settings local dot json", "edit settings local.json"),
        ("Potentially, it's. Not too hard", "Potentially, it's not too hard"),
    ])
    func qwenSlips(input: String, expected: String) {
        #expect(TextNormalizer.normalize(input) == expected)
    }

    @Test("Spoken numbers become digits", arguments: [
        ("scaling the cluster to twelve", "scaling the cluster to 12"),
        ("it took eight seconds", "it took 8 seconds"),
        ("up to forty percent", "up to 40%"),
        ("about twenty-four hosts", "about 24 hosts"),
        ("after a hundred and eighty days", "after 180 days"),
        ("we have thirty-one thousand rows", "we have 31,000 rows"),
        ("over one million records", "over 1 million records"),
        ("about seven point five", "about 7.5"),
        ("from one to one hundred", "from 1 to 100"),
        ("delivery four to five days", "delivery 4 to 5 days"),
        ("he projected the six euros", "he projected the 6 euros"),
        ("from one to three euros", "from 1 to 3 euros"),
        ("maybe two or three hours", "maybe 2 or 3 hours"),
        ("move it to EC two", "move it to EC2"),
        ("read it from S three", "read it from S3"),
        ("rank with BM twenty five", "rank with BM25"),
        ("the CR one hundred list", "the CR100 list"),
        ("about twelve to sixteen hours", "about 12 to 16 hours"),
    ])
    func numbers(input: String, expected: String) {
        #expect(TextNormalizer.normalize(input) == expected)
    }

    @Test("Ordinary text is left alone", arguments: [
        "one objective is to ship",
        "let me know at seven thirty",
        "three six nine three",
        "we said twenty twenty, then",
        "go from sixteen a hundred",
        "Twenty people came.",
        "it costs one dollar twenty-five",
        "I had had enough",
        "bye bye for now",
        "use e.g. this one at 8 a.m. today",
        "Back To The Future is a film",
        "node.js and i.e. that",
        "The plan is fine. Then we go",
        "It's two of them",
        "what are you afraid of. Then we left",
        "the dot product of two vectors",
        "it costs one euro",
        "one or two of them",
    ])
    func ordinary(input: String) {
        #expect(TextNormalizer.normalize(input) == input)
    }

    @Test("Scorer mode converts every number")
    func scorerMode() {
        #expect(TextNormalizer.spokenNumbers("Twenty four and one", all: true) == "24 and 1")
    }

    // MARK: - Daily reviews 12-02 to 12-07

    @Test("A bare \"I.\" is a pause, not a sentence end", arguments: [
        ("We basically finished it. I. Don't know why", "We basically finished it. I don't know why"),
        ("expanding explanations. I. Think they might be", "expanding explanations. I think they might be"),
        ("ECS or some other place. I. Want an end-to-end test", "ECS or some other place. I want an end-to-end test"),
        ("but I. Know it works", "but I know it works"),
    ])
    func bareIPause(input: String, expected: String) {
        #expect(TextNormalizer.normalize(input) == expected)
    }

    @Test("\"I.\" after a spelt letter or a capitalised word stays a sentence end", arguments: [
        "AWS and not from the A P I. Table checks first",
        "after World War I. The economy",
        "the A.P.I. Table checks",
        "I. Datavid is the company",
    ])
    func iSentenceEndKept(input: String) {
        #expect(TextNormalizer.normalize(input) == input)
    }

    @Test("A function word after a sentence-initial word is lowercased", arguments: [
        ("It Could be we don't have enough tests", "It could be we don't have enough tests"),
        ("Done. It Could be worse", "Done. It could be worse"),
    ])
    func sentenceStartNeighbour(input: String, expected: String) {
        #expect(TextNormalizer.normalize(input) == expected)
    }

    @Test("Titles at a sentence start keep their capitals", arguments: [
        "Back To The Future is a film",
        "Game Of Thrones was long",
        "We watched Back To The Future",
    ])
    func sentenceStartTitles(input: String) {
        #expect(TextNormalizer.normalize(input) == input)
    }

    @Test("A range left in words at a sentence start stays in words", arguments: [
        "Twenty-five to thirty minutes, probably.",
        "Four to twelve people.",
    ])
    func sentenceStartRange(input: String) {
        #expect(TextNormalizer.normalize(input) == input)
    }

    @Test("Mid-sentence ranges still become digits", arguments: [
        ("it takes twenty-five to thirty minutes", "it takes 25 to 30 minutes"),
        ("about four to five days", "about 4 to 5 days"),
        ("Then thirty minutes later", "Then 30 minutes later"),
    ])
    func midSentenceRange(input: String, expected: String) {
        #expect(TextNormalizer.normalize(input) == expected)
    }

}
