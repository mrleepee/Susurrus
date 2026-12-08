import Foundation

/// What a recorded edit changed about future behaviour: rules that will now
/// rewrite transcriptions, and terms newly added to the vocabulary. Used to
/// tell the user what Susurrus just learned.
public struct LearningOutcome: Sendable, Equatable {
    public var activatedRules: [CorrectionRule] = []
    public var promotedTerms: [String] = []

    public var isEmpty: Bool { activatedRules.isEmpty && promotedTerms.isEmpty }

    public init(activatedRules: [CorrectionRule] = [], promotedTerms: [String] = []) {
        self.activatedRules = activatedRules
        self.promotedTerms = promotedTerms
    }
}

/// Manages correction pairs from user edits, persisted to UserDefaults.
/// Provides relevance-ranked few-shot examples for the LLM cleanup prompt.
/// Auto-extracts proper noun corrections and adds them to vocabulary.
public final class CorrectionLearningManager: CorrectionLearning, @unchecked Sendable {
    private let defaults: UserDefaults
    private static let storageKey = "correctionPairs"
    /// UserDefaults key for rules. Public for the eval harness snapshot.
    public static let rulesStorageKey = "correctionRules"
    private static let rulesKey = rulesStorageKey
    public static let maxPairs = 50
    public static let maxRules = 200

    private let vocabularyManager: VocabularyManaging?

    /// Serializes load-modify-write on the shared UserDefaults keys.
    /// Recursive so a compound op like `recordCorrection` can freely call
    /// `addRule`/`setRuleEnabled` on the same thread without deadlocking,
    /// while the whole sequence stays atomic against other threads (the
    /// background dictation-stop task vs. main-thread UI edits).
    private let lock = NSRecursiveLock()

    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    /// Shared production instance backed by `UserDefaults.standard`, wired to
    /// the shared vocabulary manager. All app and view call sites must use
    /// this so rule/pair writes from dictation and UI edits share one lock.
    public static let shared = CorrectionLearningManager(vocabularyManager: VocabularyManager.shared)

    /// Invoked (outside the lock) after an edit teaches something that
    /// changes future behaviour — a rule activating or a vocabulary
    /// promotion. Set once at app startup to surface it to the user.
    public var onLearn: (@Sendable (LearningOutcome) -> Void)?

    /// Used to ask whether the vocabulary pass alone already covers a
    /// candidate rule. Stateless and cheap to hold.
    private let corrector = TranscriptCorrector()

    public init(vocabularyManager: VocabularyManaging? = nil, defaults: UserDefaults = .standard) {
        self.vocabularyManager = vocabularyManager
        self.defaults = defaults
    }

    /// Factory for testing with isolated UserDefaults.
    public static func createForTesting() -> CorrectionLearningManager {
        CorrectionLearningManager(
            defaults: EphemeralDefaults.make("correction")
        )
    }

    // MARK: - CorrectionLearning

    public func recordCorrection(raw: String, edited: String) {
        // History keeps the recogniser's raw text; the user edited the
        // normalised text. Compare like with like, or every normaliser fix
        // ("twenty four" → "24") reads as a user correction.
        let raw = TextNormalizer.normalize(raw)
        guard raw != edited else { return }

        var outcome = LearningOutcome()
        withLock {
            var pairs = loadAll()
            pairs.insert(CorrectionPair(rawText: raw, editedText: edited), at: 0)

            // Cap at max
            if pairs.count > Self.maxPairs {
                pairs = Array(pairs.prefix(Self.maxPairs))
            }

            save(pairs)

            // Learn from the edit: word-level substitutions become replacement
            // rules; proper-noun replacements are promoted to vocabulary; edits
            // that undo a rule's output disable that rule.
            disableReversedRules(raw: raw, edited: edited)
            outcome = learnFromEdit(raw: raw, edited: edited)
        }
        // Outside the lock: the callback is arbitrary app code (notifications).
        if !outcome.isEmpty { onLearn?(outcome) }
    }

    public func relevantCorrections(for text: String, limit: Int) -> [CorrectionPair] {
        let all = loadAll()
        guard !all.isEmpty else { return [] }

        let queryWords = Set(text.lowercased().split(separator: " ").map(String.init))

        let scored = all.map { pair -> (pair: CorrectionPair, score: Double) in
            let pairWords = Set(pair.rawText.lowercased().split(separator: " ").map(String.init))
            let intersection = queryWords.intersection(pairWords).count
            let union = queryWords.union(pairWords).count
            let jaccard = union > 0 ? Double(intersection) / Double(union) : 0
            return (pair, jaccard)
        }

        return scored
            .sorted { $0.score > $1.score }
            .prefix(limit)
            .map(\.pair)
    }

    public func allCorrections() -> [CorrectionPair] {
        loadAll()
    }

    public func clearCorrections() {
        withLock { defaults.removeObject(forKey: Self.storageKey) }
    }

    public func fewShotString(for text: String, limit: Int) -> String {
        let pairs = relevantCorrections(for: text, limit: limit)
        guard !pairs.isEmpty else { return "" }

        return pairs.map { pair in
            "Raw: \"\(pair.rawText)\" → Fixed: \"\(pair.editedText)\""
        }.joined(separator: "\n")
    }

    // MARK: - Correction rules

    /// All stored rules, enabled or not.
    public func rules() -> [CorrectionRule] {
        guard let data = defaults.data(forKey: Self.rulesKey) else { return [] }
        return (try? JSONDecoder().decode([CorrectionRule].self, from: data)) ?? []
    }

    /// Rules eligible for application by the transcript corrector.
    public func activeRules() -> [CorrectionRule] {
        rules().filter(\.enabled)
    }

    /// Add a rule, merging with an existing rule for the same match
    /// (same-replacement sightings bump hitCount; a different replacement
    /// supersedes the old one).
    public func addRule(_ rule: CorrectionRule) {
        withLock {
            var all = rules()
            if let i = all.firstIndex(where: { $0.match == rule.match }) {
                if all[i].replacement == rule.replacement {
                    all[i].hitCount += rule.hitCount
                    all[i].enabled = all[i].enabled || rule.enabled
                    // fireCount is deliberately not merged: the incoming rule
                    // is freshly minted and has never fired.
                } else {
                    // A new replacement is a new rule — fireCount and id reset,
                    // which is correct. An in-flight recordFires for the old id
                    // then finds nothing and is harmlessly dropped.
                    all[i] = rule
                }
            } else {
                all.insert(rule, at: 0)
                if all.count > Self.maxRules {
                    all = Array(all.prefix(Self.maxRules))
                }
            }
            saveRules(all)
        }
    }

    /// Credit rules that actually rewrote a final transcript. Called once per
    /// dictation from the app layer — never from the corrector, and never from
    /// the streaming preview, which would inflate counts ~10× per second.
    public func recordFires(ruleIDs: [UUID]) {
        guard !ruleIDs.isEmpty else { return }
        var counts: [UUID: Int] = [:]
        for id in ruleIDs { counts[id, default: 0] += 1 }

        withLock {
            var all = rules()
            var changed = false
            let now = Date()
            for i in all.indices {
                guard let n = counts[all[i].id] else { continue }
                all[i].fireCount += n
                all[i].lastFiredAt = now
                changed = true
            }
            // A rule deleted mid-session leaves nothing to credit.
            if changed {
                saveRules(all)
            }
        }
    }

    public func removeRule(id: UUID) {
        withLock {
            var all = rules()
            all.removeAll { $0.id == id }
            saveRules(all)
        }
    }

    public func setRuleEnabled(id: UUID, enabled: Bool) {
        withLock {
            var all = rules()
            guard let i = all.firstIndex(where: { $0.id == id }) else { return }
            all[i].enabled = enabled
            saveRules(all)
        }
    }

    public func clearRules() {
        withLock { defaults.removeObject(forKey: Self.rulesKey) }
    }

    private func saveRules(_ rules: [CorrectionRule]) {
        guard let data = try? JSONEncoder().encode(rules) else { return }
        defaults.set(data, forKey: Self.rulesKey)
    }

    // MARK: - Learning from edits

    /// Maximum words on either side of a learned substitution.
    private static let maxRuleWords = 3

    /// A rule auto-applies after this many sightings (immediately when the
    /// replacement is a known vocabulary term or proper noun).
    private static let ruleActivationSightings = 2

    /// If the user's edit turns a rule's replacement back into its match,
    /// the rule was wrong for them — stop applying it. Batched into one
    /// load-modify-write (caller already holds the lock).
    private func disableReversedRules(raw: String, edited: String) {
        // Whole-word phrase containment via padded joins. Plain substring
        // matching disabled any rule whose match is a substring of its own
        // replacement ("rinda" → "Brinda") the moment an unrelated edit
        // mentioned the replacement anywhere.
        let rawJoined = " " + Self.tokenize(raw).map(\.key).joined(separator: " ") + " "
        let editedJoined = " " + Self.tokenize(edited).map(\.key).joined(separator: " ") + " "
        var all = rules()
        var changed = false
        for i in all.indices where all[i].enabled {
            let replacementKey = Self.tokenize(all[i].replacement).map(\.key).joined(separator: " ")
            guard !replacementKey.isEmpty else { continue }
            if rawJoined.contains(" " + replacementKey + " "),
               editedJoined.contains(" " + all[i].match + " ") {
                all[i].enabled = false
                changed = true
            }
        }
        if changed { saveRules(all) }
    }

    /// Word-align raw vs edited (LCS diff); each substitution segment of
    /// ≤3 words per side becomes a correction rule, and proper-noun
    /// replacements are promoted to vocabulary. Returns what the edit
    /// changed about future behaviour, for user-facing surfacing.
    @discardableResult
    private func learnFromEdit(raw: String, edited: String) -> LearningOutcome {
        var outcome = LearningOutcome()
        let rawTokens = Self.tokenize(raw)
        let editedTokens = Self.tokenize(edited)
        guard !rawTokens.isEmpty, !editedTokens.isEmpty else { return outcome }

        let existingTerms = Set(
            (vocabularyManager?.entries() ?? []).map { $0.term.lowercased() }
        )

        let alignment = Self.align(rawTokens.map(\.key), editedTokens.map(\.key))

        // Case-only fixes at matched positions ("databid" → "DataBid") never
        // appear as mismatches — the keys are equal, so the LCS walk treats
        // them as aligned. Promote these to vocabulary — but only when the
        // edited form actually looks like a proper noun. Sentence
        // restructuring flips ordinary words between "Voice" and "voice";
        // production data showed those flooding the vocabulary with
        // lowercase common words that waste the prompt-token budget.
        if let vocab = vocabularyManager {
            for (i, j) in alignment.matches {
                let rawTok = rawTokens[i], editedTok = editedTokens[j]
                guard rawTok.display != editedTok.display,
                      !existingTerms.contains(editedTok.display.lowercased()),
                      // Text-initial capitalization is convention, not
                      // signal — there, only CamelCase/ALLCAPS qualify.
                      ProperNoun.looksLikeProperNoun(editedTok.display, isSentenceInitial: j == 0),
                      !fuzzyMatchesExistingTerm(editedTok.display) else { continue }
                if vocab.addEntry(VocabularyEntry(term: editedTok.display, category: ProperNoun.guessCategory(editedTok.display))) {
                    outcome.promotedTerms.append(editedTok.display)
                }
            }
        }

        for (rawRange, editedRange) in alignment.mismatches {
            // Substitutions only — pure insertions/deletions aren't
            // "X misheard as Y" evidence.
            guard !rawRange.isEmpty, !editedRange.isEmpty,
                  rawRange.count <= Self.maxRuleWords,
                  editedRange.count <= Self.maxRuleWords else { continue }

            let match = rawTokens[rawRange].map(\.key).joined(separator: " ")
            let replacement = editedTokens[editedRange].map(\.display).joined(separator: " ")
            guard !match.isEmpty, !replacement.isEmpty else { continue }
            // Case-only difference (equal keys) is handled by the matched-pairs
            // pass above, not as a rule.
            guard match != replacement.lowercased() else { continue }

            // Vocabulary promotion for single-word proper-noun replacements.
            // Skip candidates that fuzzy-match an existing term: promoting
            // "Sussurus" beside "Susurrus" pollutes the vocab with typo
            // variants and splits usage stats between them.
            var replacementKnown = existingTerms.contains(replacement.lowercased())
            if editedRange.count == 1, let vocab = vocabularyManager, !replacementKnown {
                let word = editedTokens[editedRange.lowerBound].display
                if ProperNoun.looksLikeProperNoun(word), !fuzzyMatchesExistingTerm(word) {
                    if vocab.addEntry(VocabularyEntry(term: word, category: ProperNoun.guessCategory(word))) {
                        outcome.promotedTerms.append(word)
                    }
                    replacementKnown = true
                }
            }

            // If the vocabulary pass already produces this result, the rule is
            // pure redundancy carrying exact-match false-positive risk. The
            // term is the durable artefact: it also biases Whisper up front,
            // where it prevents the error instead of patching it afterwards.
            // Checked after promotion so a just-added term counts.
            if let vocab = vocabularyManager,
               corrector.vocabularyAlreadyProduces(replacement, from: match, vocabulary: vocab.entries()) {
                // Retire any earlier rule for this match. Self-healing: delete
                // the vocabulary term later and the next identical edit mints
                // the rule again normally.
                if let stale = rules().first(where: { $0.match == match }),
                   stale.source == .learned, stale.enabled {
                    setRuleEnabled(id: stale.id, enabled: false)
                }
                continue
            }

            // A match made entirely of common English words ("and while")
            // that maps to a *different* word will collide with legitimate
            // speech — never fast-path activate it; require the second
            // sighting. Join/casing fixes ("mark logic" → "MarkLogic",
            // same letters) stay on the fast path.
            // Common words rewritten as other common words ("They need a
            // lane" → "I need Elaine" minted `they` → `I`) are rewordings,
            // not mishearings: a rule would rewrite every future "they".
            if Self.isReword(match: match, replacement: replacement) { continue }

            // Never learn a rule that rewrites a vocabulary term. "Niko" →
            // "explainer" (12-07) was a one-off mishearing; a second sighting
            // would have activated it and rewritten the friend's name in
            // every later dictation, undoing a term the user added on purpose.
            if existingTerms.contains(match) { continue }

            let matchIsCommonPhrase = Self.isRiskyCommonPhraseMatch(match: match, replacement: replacement)

            // Multi-word matches never fast-path, whatever the replacement.
            // "your eyes" → "URIs" activated off a single sighting because
            // "URIs" was known vocabulary, and then rewrote every legitimate
            // "your eyes". isRiskyCommonPhraseMatch cannot catch that class:
            // it needs *every* word to be common, and CommonWords is ~700
            // entries against an unbounded tail of ordinary English ("eyes",
            // "paths"). Requiring corroboration needs no word list at all.
            // Multi-word joins that vocabulary handles never reach here — they
            // were suppressed above.
            let requiresCorroboration = rawRange.count > 1 || matchIsCommonPhrase

            let wasEnabled = rules().first(where: { $0.match == match })?.enabled ?? false

            let rule = CorrectionRule(
                match: match,
                replacement: replacement,
                enabled: replacementKnown && !requiresCorroboration
            )
            addRule(rule)
            // Second sighting activates.
            if let stored = rules().first(where: { $0.match == rule.match }),
               stored.hitCount >= Self.ruleActivationSightings, !stored.enabled {
                setRuleEnabled(id: stored.id, enabled: true)
            }
            // Report rules that this edit switched from inert to active —
            // they'll now rewrite future transcriptions.
            if !wasEnabled,
               let final = rules().first(where: { $0.match == rule.match }),
               final.enabled {
                outcome.activatedRules.append(final)
            }
        }
        return outcome
    }

    /// Whether a promotion candidate is a near-duplicate (same phonetic
    /// key, tiny edit distance) of a term already in the vocabulary.
    private func fuzzyMatchesExistingTerm(_ candidate: String) -> Bool {
        guard let vocab = vocabularyManager else { return false }
        let normalized = Self.normalizeForFuzzy(candidate)
        return vocab.entries().contains {
            TranscriptCorrector.isFuzzyMatch(normalized, Self.normalizeForFuzzy($0.term))
        }
    }

    private static func normalizeForFuzzy(_ word: String) -> String {
        word.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    /// A rule whose match is entirely common English words AND whose
    /// replacement isn't just a joined/recased form of those words (same
    /// letters) would rewrite legitimate speech — "and while" → "Anwar"
    /// must not activate off one sighting, but "mark logic" → "MarkLogic"
    /// is safe.
    /// Both sides made only of common words, and different words.
    static func isReword(match: String, replacement: String) -> Bool {
        guard normalizeForFuzzy(match) != normalizeForFuzzy(replacement) else { return false }
        let allCommon: (String) -> Bool = { side in
            let words = side.split(whereSeparator: { $0.isWhitespace }).map { TranscriptCorrector.normalize(String($0)) }
            return !words.isEmpty && words.allSatisfy { CommonWords.contains($0) }
        }
        return allCommon(match) && allCommon(replacement)
    }

    static func isRiskyCommonPhraseMatch(match: String, replacement: String) -> Bool {
        guard normalizeForFuzzy(match) != normalizeForFuzzy(replacement) else { return false }
        return match
            .split(separator: " ")
            .allSatisfy { CommonWords.contains(String($0)) }
    }

    // MARK: - One-time cleanup of pre-guard learning data

    // Bump the suffix when the cleanup criteria widen (e.g. CommonWords
    // additions) so the sweep runs once more on existing data.
    private static let learningQualityMigrationKey = "learningQualityMigration3"

    /// The app's own name. Production data had the misspelling "Sussurus" in
    /// the vocabulary with the correct spelling absent entirely, plus a rule
    /// actively teaching it — so the app was training itself to get its own
    /// name wrong.
    private static let canonicalAppName = "Susurrus"

    /// Lowercase words auto-promoted by mis-parsed edits. They escaped the
    /// migration-2 sweep only because they aren't in `CommonWords`. Kept as an
    /// explicit list rather than a heuristic: a vocabulary entry can only be
    /// deleted, never disabled, and wrongly removing a term the user added but
    /// hasn't yet dictated is a silent, undiagnosable regression.
    private static let junkTerms: Set<String> = ["delta", "dictation", "exclude"]

    /// Repairs data written before the current guards existed. Runs once.
    ///
    /// Sweeps, in order: lowercase common-word vocabulary junk and risky
    /// single-sighting rules (migration 2, idempotent on re-run); rules the
    /// vocabulary pass already covers; multi-word rules that fast-pathed
    /// before corroboration was required; the app-name misspelling; explicit
    /// junk terms; and near-duplicate vocabulary entries.
    ///
    /// Every rule sweep is restricted to `.learned` — a manual rule is the
    /// user's explicit instruction and is never touched by inference.
    @discardableResult
    public func runLearningQualityMigration()
        -> (removedTerms: [String], addedTerms: [String], disabledRules: [String]) {
        guard !defaults.bool(forKey: Self.learningQualityMigrationKey) else { return ([], [], []) }

        var removedTerms: [String] = []
        var addedTerms: [String] = []
        var disabledRules: [String] = []
        withLock {
            if let vocab = vocabularyManager {
                let junk = vocab.entries().filter { entry in
                    entry.term == entry.term.lowercased()
                        && (CommonWords.contains(Self.normalizeForFuzzy(entry.term))
                            || Self.junkTerms.contains(Self.normalizeForFuzzy(entry.term)))
                }
                for entry in junk {
                    vocab.removeEntry(id: entry.id)
                    removedTerms.append(entry.term)
                }

                // Restore the canonical app name before deduping, so the
                // use-count heuristic below can't preserve the misspelling —
                // which on real data is the variant with all the usage.
                let canonicalNorm = Self.normalizeForFuzzy(Self.canonicalAppName)
                if !vocab.entries().contains(where: { $0.term == Self.canonicalAppName }) {
                    if vocab.addEntry(VocabularyEntry(term: Self.canonicalAppName, category: .product)) {
                        addedTerms.append(Self.canonicalAppName)
                    }
                }
                for entry in vocab.entries()
                where entry.term != Self.canonicalAppName
                    && TranscriptCorrector.isFuzzyMatch(Self.normalizeForFuzzy(entry.term), canonicalNorm) {
                    vocab.removeEntry(id: entry.id)
                    removedTerms.append(entry.term)
                }

                // Near-duplicate dedupe ("Harnadh"/"Harandh"): keep the term
                // with more observed usage, falling back to the earlier entry
                // so the outcome is deterministic.
                var kept: [VocabularyEntry] = []
                for entry in vocab.entries() {
                    let norm = Self.normalizeForFuzzy(entry.term)
                    guard let twinIndex = kept.firstIndex(where: {
                        TranscriptCorrector.isFuzzyMatch(Self.normalizeForFuzzy($0.term), norm)
                    }) else {
                        kept.append(entry)
                        continue
                    }
                    if (entry.useCount ?? 0) > (kept[twinIndex].useCount ?? 0) {
                        vocab.removeEntry(id: kept[twinIndex].id)
                        removedTerms.append(kept[twinIndex].term)
                        kept[twinIndex] = entry
                    } else {
                        vocab.removeEntry(id: entry.id)
                        removedTerms.append(entry.term)
                    }
                }
            }

            let vocabEntries = vocabularyManager?.entries() ?? []
            var all = rules()
            var changed = false
            // Learned rules only — manual rules are a deliberate user choice.
            for i in all.indices where all[i].enabled && all[i].source == .learned {
                let match = all[i].match, replacement = all[i].replacement
                let isRiskySingleSighting = all[i].hitCount < Self.ruleActivationSightings
                    && Self.isRiskyCommonPhraseMatch(match: match, replacement: replacement)
                // Redundant with the vocabulary pass, which handles it without
                // the exact-match false-positive risk.
                let vocabularyCovers = !vocabEntries.isEmpty
                    && corrector.vocabularyAlreadyProduces(replacement, from: match, vocabulary: vocabEntries)
                // Retroactively applies the corroboration requirement: these
                // activated off one sighting under the old fast path.
                let uncorroboratedMultiWord = match.contains(" ")
                    && all[i].hitCount < Self.ruleActivationSightings
                // A rule producing a term this migration just deleted would go
                // on reintroducing it. "sysaurus" → "Sussurus" is the live
                // case: once the misspelling leaves the vocabulary, the rule
                // is the only thing still teaching it.
                let producesRemovedTerm = removedTerms.contains(replacement)

                guard isRiskySingleSighting || vocabularyCovers
                    || uncorroboratedMultiWord || producesRemovedTerm else { continue }
                all[i].enabled = false
                disabledRules.append("\(match)→\(replacement)")
                changed = true
            }
            if changed { saveRules(all) }

            defaults.set(true, forKey: Self.learningQualityMigrationKey)
        }
        return (removedTerms, addedTerms, disabledRules)
    }

    // MARK: - Word alignment

    struct EditToken {
        /// Original word with edge punctuation stripped.
        let display: String
        /// Lowercased comparison key.
        let key: String
    }

    static func tokenize(_ text: String) -> [EditToken] {
        text.split(whereSeparator: \.isWhitespace).compactMap { raw in
            // Unit signs are part of the word: trimming them turned the edit
            // "1 hundred percent" → "100%" into a rule that writes "100".
            let display = String(raw).trimmingCharacters(
                in: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "'%£$€")).inverted
            )
            // The key stays symbol-free: it becomes a rule's match, and the
            // corrector's word tokens never contain these signs.
            let key = display.lowercased().filter { !"%£$€".contains($0) }
            guard !key.isEmpty else { return nil }
            return EditToken(display: display, key: key)
        }
    }

    /// LCS word alignment of `a` and `b`: matched index pairs (equal at that
    /// position) and contiguous mismatch regions between them.
    static func align(
        _ a: [String],
        _ b: [String]
    ) -> (matches: [(Int, Int)], mismatches: [(Range<Int>, Range<Int>)]) {
        let n = a.count, m = b.count
        var dp = Array(repeating: [Int](repeating: 0, count: m + 1), count: n + 1)
        for i in stride(from: n - 1, through: 0, by: -1) {
            for j in stride(from: m - 1, through: 0, by: -1) {
                dp[i][j] = a[i] == b[j]
                    ? dp[i + 1][j + 1] + 1
                    : Swift.max(dp[i + 1][j], dp[i][j + 1])
            }
        }

        var matches: [(Int, Int)] = []
        var mismatches: [(Range<Int>, Range<Int>)] = []
        var i = 0, j = 0
        while i < n || j < m {
            if i < n, j < m, a[i] == b[j] {
                matches.append((i, j))
                i += 1; j += 1
                continue
            }
            let si = i, sj = j
            while i < n || j < m {
                if i < n, j < m, a[i] == b[j] { break }
                if j == m || (i < n && dp[i + 1][j] >= dp[i][j + 1]) {
                    i += 1
                } else {
                    j += 1
                }
            }
            mismatches.append((si..<i, sj..<j))
        }
        return (matches, mismatches)
    }

    /// Contiguous mismatch regions from an LCS word alignment of `a` and `b`.
    static func mismatchRegions(_ a: [String], _ b: [String]) -> [(Range<Int>, Range<Int>)] {
        align(a, b).mismatches
    }

    // MARK: - Persistence

    private func loadAll() -> [CorrectionPair] {
        guard let data = defaults.data(forKey: Self.storageKey) else { return [] }
        return (try? JSONDecoder().decode([CorrectionPair].self, from: data)) ?? []
    }

    private func save(_ pairs: [CorrectionPair]) {
        guard let data = try? JSONEncoder().encode(pairs) else { return }
        defaults.set(data, forKey: Self.storageKey)
    }
}
