import Foundation
import Testing
@testable import SusurrusKit

@Suite("TranscriptCorrector Tests")
struct TranscriptCorrectorTests {

    private let corrector = TranscriptCorrector()

    private func vocab(_ terms: [(String, VocabularyCategory)]) -> [VocabularyEntry] {
        terms.map { VocabularyEntry(term: $0.0, category: $0.1) }
    }

    // MARK: - Unicode / diacritics

    @Test("ASCII transcription matches accented vocabulary term")
    func diacriticInsensitiveMatch() {
        let outcome = corrector.correct(
            "talked to renee about the launch",
            vocabulary: vocab([("Renée", .person)]),
            rules: []
        )
        #expect(outcome.text == "talked to Renée about the launch")
    }

    @Test("Accented word stays one token and gets vocab casing")
    func accentedWordSingleToken() {
        let outcome = corrector.correct(
            "met françois at the office",
            vocabulary: vocab([("François", .person)]),
            rules: []
        )
        #expect(outcome.text == "met François at the office")
    }

    // MARK: - No-op safety

    @Test("Empty vocab and rules leave text untouched")
    func noopWithoutConfig() {
        let outcome = corrector.correct("Hello there, this is a test.", vocabulary: [], rules: [])
        #expect(outcome.text == "Hello there, this is a test.")
        #expect(outcome.changes.isEmpty)
    }

    @Test("Clean text with irrelevant vocab is unchanged")
    func cleanTextUnchanged() {
        let outcome = corrector.correct(
            "The meeting is at three tomorrow.",
            vocabulary: vocab([("MarkLogic", .technical), ("Susurrus", .product)]),
            rules: []
        )
        #expect(outcome.text == "The meeting is at three tomorrow.")
        #expect(outcome.changes.isEmpty)
    }

    // MARK: - Exact-normalized vocabulary matches

    @Test("Split compound joins to vocab term: mark logic → MarkLogic")
    func splitCompoundJoins() {
        let outcome = corrector.correct(
            "We use mark logic for the database.",
            vocabulary: vocab([("MarkLogic", .technical)]),
            rules: []
        )
        #expect(outcome.text == "We use MarkLogic for the database.")
        #expect(outcome.changes.count == 1)
    }

    @Test("Casing enforced on exact hit: sparql → SPARQL")
    func casingEnforced() {
        let outcome = corrector.correct(
            "Write the sparql query first.",
            vocabulary: vocab([("SPARQL", .technical)]),
            rules: []
        )
        #expect(outcome.text == "Write the SPARQL query first.")
    }

    @Test("Acronym category forces uppercase")
    func acronymUppercased() {
        let outcome = corrector.correct(
            "Check the qas pipeline.",
            vocabulary: [VocabularyEntry(term: "qas", category: .acronym)],
            rules: []
        )
        #expect(outcome.text == "Check the QAS pipeline.")
    }

    @Test("Multi-word term already correct is untouched")
    func correctMultiWordUntouched() {
        let outcome = corrector.correct(
            "The Trust Signals project is live.",
            vocabulary: vocab([("Trust Signals", .project)]),
            rules: []
        )
        #expect(outcome.text == "The Trust Signals project is live.")
        #expect(outcome.changes.isEmpty)
    }

    @Test("No join across sentence punctuation")
    func noJoinAcrossPunctuation() {
        let outcome = corrector.correct(
            "I met Mark. Logic is fun.",
            vocabulary: vocab([("MarkLogic", .technical)]),
            rules: []
        )
        #expect(outcome.text == "I met Mark. Logic is fun.")
    }

    // MARK: - Fuzzy vocabulary matches

    @Test("Phonetic fuzzy: sparkle → SPARQL")
    func fuzzySparkle() {
        let outcome = corrector.correct(
            "Run the sparkle query against the store.",
            vocabulary: vocab([("SPARQL", .technical)]),
            rules: []
        )
        #expect(outcome.text == "Run the SPARQL query against the store.")
    }

    @Test("Misspelling fuzzy: susurus → Susurrus")
    func fuzzyMisspelling() {
        let outcome = corrector.correct(
            "I opened susurus and started dictating.",
            vocabulary: vocab([("Susurrus", .product)]),
            rules: []
        )
        #expect(outcome.text == "I opened Susurrus and started dictating.")
    }

    @Test("Split fuzzy: data vid → Datavid")
    func fuzzySplit() {
        let outcome = corrector.correct(
            "The data vid team shipped it.",
            vocabulary: vocab([("Datavid", .company)]),
            rules: []
        )
        #expect(outcome.text == "The Datavid team shipped it.")
    }

    // MARK: - False-positive guards

    @Test("Common word never fuzzy-corrected: person stays person")
    func commonWordGuard() {
        let outcome = corrector.correct(
            "That person is waiting outside.",
            vocabulary: vocab([("Pearson", .person)]),
            rules: []
        )
        #expect(outcome.text == "That person is waiting outside.")
        #expect(outcome.changes.isEmpty)
    }

    @Test("Common word never case-corrected: may stays lowercase")
    func commonWordCaseGuard() {
        let outcome = corrector.correct(
            "It may rain later.",
            vocabulary: vocab([("May", .person)]),
            rules: []
        )
        #expect(outcome.text == "It may rain later.")
    }

    @Test("Short words are not fuzzy-matched")
    func shortWordsSkipped() {
        let outcome = corrector.correct(
            "The cat sat on the mat.",
            vocabulary: vocab([("CATS", .acronym)]),
            rules: []
        )
        #expect(outcome.text == "The cat sat on the mat.")
    }

    @Test("Distant words are not fuzzy-matched")
    func distantWordsSkipped() {
        let outcome = corrector.correct(
            "The sprinkler is broken.",
            vocabulary: vocab([("SPARQL", .technical)]),
            rules: []
        )
        #expect(outcome.text == "The sprinkler is broken.")
    }

    // MARK: - Rules

    @Test("Learned rule applies")
    func ruleApplies() {
        let rule = CorrectionRule(match: "core b", replacement: "CoRB")
        let outcome = corrector.correct(
            "Reprocess it with core b overnight.",
            vocabulary: [],
            rules: [rule]
        )
        #expect(outcome.text == "Reprocess it with CoRB overnight.")
    }

    @Test("Rule preserves sentence-initial capitalization for lowercase replacements")
    func ruleSentenceCase() {
        let rule = CorrectionRule(match: "gonna", replacement: "going to")
        let outcome = corrector.correct(
            "Gonna ship it today.",
            vocabulary: [],
            rules: [rule]
        )
        #expect(outcome.text == "Going to ship it today.")
    }

    @Test("Rule with intentional casing is not sentence-cased")
    func ruleKeepsIntentionalCasing() {
        let rule = CorrectionRule(match: "eye phone", replacement: "iPhone")
        let outcome = corrector.correct(
            "Eye phone is charging.",
            vocabulary: [],
            rules: [rule]
        )
        #expect(outcome.text == "iPhone is charging.")
    }

    @Test("Disabled rule is ignored")
    func disabledRuleIgnored() {
        let rule = CorrectionRule(match: "core b", replacement: "CoRB", enabled: false)
        let outcome = corrector.correct(
            "Use core b for this.",
            vocabulary: [],
            rules: [rule]
        )
        #expect(outcome.text == "Use core b for this.")
    }

    @Test("Rules run before vocab and both apply")
    func rulesAndVocabCompose() {
        let rule = CorrectionRule(match: "core b", replacement: "CoRB")
        let outcome = corrector.correct(
            "Use core b with mark logic.",
            vocabulary: vocab([("MarkLogic", .technical)]),
            rules: [rule]
        )
        #expect(outcome.text == "Use CoRB with MarkLogic.")
        #expect(outcome.changes.count == 2)
    }

    // MARK: - Metrics helpers

    @Test("Phonetic keys collapse confusable spellings")
    func phoneticKeys() {
        #expect(TranscriptCorrector.phoneticKey("sparql") == TranscriptCorrector.phoneticKey("sparkle"))
        #expect(TranscriptCorrector.phoneticKey("susurrus") == TranscriptCorrector.phoneticKey("susurus"))
        #expect(TranscriptCorrector.phoneticKey("marklogic") != TranscriptCorrector.phoneticKey("markdown"))
        #expect(TranscriptCorrector.isFuzzyMatch("belvinda", "balvinder"))
        #expect(TranscriptCorrector.isFuzzyMatch("hanad", "harnadh"))
        // Plain keys still match when only one side has a droppable r.
        #expect(TranscriptCorrector.isFuzzyMatch("harandh", "harnadh"))
    }

    @Test("Non-rhotic r: dropped after a vowel unless a vowel follows")
    func nonRhoticR() {
        #expect(TranscriptCorrector.droppingNonRhoticR("balvinder") == "balvinde")
        #expect(TranscriptCorrector.droppingNonRhoticR("harnadh") == "hanadh")
        #expect(TranscriptCorrector.droppingNonRhoticR("very") == "very")
        #expect(TranscriptCorrector.droppingNonRhoticR("brown") == "brown")
        #expect(TranscriptCorrector.fuzzyDistance("hanad", "harnadh") == 1)
    }

    @Test("Names whose r isn't spoken are corrected: Belvinda, Hanad")
    func nonRhoticNames() {
        let names = vocab([("Balvinder", .person), ("Harnadh", .person)])
        #expect(corrector.correct("Belvinda has the ops numbers.", vocabulary: names, rules: []).text
                == "Balvinder has the ops numbers.")
        #expect(corrector.correct("so Hanad can start the import", vocabulary: names, rules: []).text
                == "so Harnadh can start the import")
    }

    @Test("Ordinary words with r's don't become vocabulary terms")
    func nonRhoticNoFalseFires() {
        let terms = vocab([("Balvinder", .person), ("Harnadh", .person), ("Rodney", .person),
                           ("Wrangler", .technical), ("StarRocks", .technical), ("Posthog", .product),
                           ("Datavid", .company), ("Schengen", .place), ("Cypher", .technical)])
        let text = "The water order for the hard drives started later than the border report said."
        let outcome = corrector.correct(text, vocabulary: terms, rules: [])
        #expect(outcome.text == text)
        #expect(outcome.changes.isEmpty)
    }

    @Test("Plain query is not rewritten to XQuery; spoken x query still joins")
    func queryStaysQuery() {
        let terms = vocab([("XQuery", .technical)])
        #expect(corrector.correct("what format is the query graph", vocabulary: terms, rules: []).text
                == "what format is the query graph")
        #expect(corrector.correct("two queries ran", vocabulary: terms, rules: []).text == "two queries ran")
        #expect(corrector.correct("the x query module", vocabulary: terms, rules: []).text == "the XQuery module")
    }

    @Test("Short words don't get the unspoken-r allowance: base, rash stay")
    func nonRhoticShortWords() {
        let terms = vocab([("Basher", .custom), ("Rasher", .custom)])
        let text = "review the code base for a rash of errors"
        #expect(corrector.correct(text, vocabulary: terms, rules: []).text == text)
        #expect(corrector.correct("so that Rasha works the same", vocabulary: terms, rules: []).text
                == "so that Rasher works the same")
    }

    @Test("Damerau-Levenshtein handles transpositions")
    func editDistance() {
        #expect(TranscriptCorrector.damerauLevenshtein("abc", "abc") == 0)
        #expect(TranscriptCorrector.damerauLevenshtein("abc", "acb") == 1)
        #expect(TranscriptCorrector.damerauLevenshtein("sparkle", "sparql") == 2)
        #expect(TranscriptCorrector.damerauLevenshtein("", "abc") == 3)
    }

    @Test("Normalization strips case, spaces, and punctuation")
    func normalization() {
        #expect(TranscriptCorrector.normalize("Mark Logic") == "marklogic")
        #expect(TranscriptCorrector.normalize("Lead's") == "leads")
        #expect(TranscriptCorrector.normalize("242 C3") == "242c3")
    }

    // MARK: - Possessive rule matches (review 12-04)

    @Test("A rule matches a possessive and keeps the 's")
    func rulePossessive() {
        let rule = CorrectionRule(match: "dev4", replacement: "dev-full")
        let outcome = corrector.correct(
            "It runs on Dev4 and Dev4's forest is bigger.",
            vocabulary: [],
            rules: [rule]
        )
        #expect(outcome.text == "It runs on dev-full and dev-full's forest is bigger.")
    }

    @Test("A name rule keeps the possessive")
    func ruleNamePossessive() {
        let rule = CorrectionRule(match: "devia", replacement: "Divya")
        let outcome = corrector.correct("I read devia's notes.", vocabulary: [], rules: [rule])
        #expect(outcome.text == "I read Divya's notes.")
    }

    @Test("A rule on an everyday word does not match its contraction")
    func ruleNotContraction() {
        let rule = CorrectionRule(match: "it", replacement: "IT")
        let outcome = corrector.correct("it's fine", vocabulary: [], rules: [rule])
        #expect(outcome.text == "it's fine")
    }

}

@Suite("CorrectionRule storage Tests")
struct CorrectionRuleStorageTests {

    @Test("addRule stores and activeRules filters disabled")
    func addAndFilter() {
        let mgr = CorrectionLearningManager.createForTesting()
        mgr.addRule(CorrectionRule(match: "core b", replacement: "CoRB"))
        mgr.addRule(CorrectionRule(match: "gonna", replacement: "going to", enabled: false))
        #expect(mgr.rules().count == 2)
        #expect(mgr.activeRules().count == 1)
        #expect(mgr.activeRules()[0].replacement == "CoRB")
    }

    @Test("addRule merges same match and replacement by bumping hitCount")
    func mergesSameRule() {
        let mgr = CorrectionLearningManager.createForTesting()
        mgr.addRule(CorrectionRule(match: "core b", replacement: "CoRB"))
        mgr.addRule(CorrectionRule(match: "Core B", replacement: "CoRB"))
        let all = mgr.rules()
        #expect(all.count == 1)
        #expect(all[0].hitCount == 2)
    }

    @Test("addRule with different replacement supersedes")
    func supersedesDifferentReplacement() {
        let mgr = CorrectionLearningManager.createForTesting()
        mgr.addRule(CorrectionRule(match: "core b", replacement: "CoRB"))
        mgr.addRule(CorrectionRule(match: "core b", replacement: "Corb2"))
        let all = mgr.rules()
        #expect(all.count == 1)
        #expect(all[0].replacement == "Corb2")
    }

    @Test("removeRule and setRuleEnabled work")
    func removeAndToggle() {
        let mgr = CorrectionLearningManager.createForTesting()
        let rule = CorrectionRule(match: "core b", replacement: "CoRB")
        mgr.addRule(rule)
        mgr.setRuleEnabled(id: rule.id, enabled: false)
        #expect(mgr.activeRules().isEmpty)
        mgr.removeRule(id: rule.id)
        #expect(mgr.rules().isEmpty)
    }
}
