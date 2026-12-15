import Foundation

/// Deterministic transcript corrector. Runs on every final transcript
/// (before any optional LLM pass) in three conceptual passes:
///
/// 1. **Learned rules** — exact n-gram replacements from past user edits.
/// 2. **Vocabulary matching** — exact-normalized hits ("mark logic" →
///    "MarkLogic", "sparql" → "SPARQL") and fuzzy phonetic hits
///    ("sparkle" → "SPARQL", "susurus" → "Susurrus").
/// 3. **Casing enforcement** — falls out of pass 2: any case-insensitive
///    vocab hit is rewritten to the stored casing (acronyms uppercased).
///
/// False-positive guard: single common English words (top-frequency list)
/// are never rewritten, so "person" can't become a vocab name like "Pearson".
/// Multi-word joins ("mark logic" → "marklogic") are exempt from the guard
/// when they normalize exactly to a vocab term — that collision is a strong
/// signal, not an accident.
public struct TranscriptCorrector: TranscriptCorrecting {

    /// Maximum n-gram window width, in words.
    private static let maxWindow = 3

    /// Fuzzy matches require at least this many alphanumeric characters
    /// on both sides — short words are too easy to false-positive.
    static let minFuzzyLength = 4

    /// Maximum normalized Damerau-Levenshtein distance ratio for a fuzzy hit.
    static let maxFuzzyRatio = 0.3

    /// Maximum absolute character-count difference for a fuzzy hit. Without
    /// this, a wide n-gram window can "swallow" a whole extra word: e.g.
    /// "the trust signals" (15 chars) sits within ratio 0.3 of "trustsignals"
    /// (12 chars) purely because the 3 deletions are cheap relative to the
    /// longer string. Fuzzy matching is for misspellings, not word-boundary
    /// slop, so the lengths must stay close.
    static let maxFuzzyLengthDiff = 2

    public init() {}

    // MARK: - Entry point

    /// Pure: never writes, never touches a singleton. That is deliberate and
    /// load-bearing — this runs on the ~10 Hz streaming preview as well as on
    /// final text, so a corrector that recorded its own fire counts would
    /// inflate them by orders of magnitude. Changes carry a `CorrectionOrigin`
    /// instead, and the caller decides which pass to count (final text only).
    public func correct(
        _ text: String,
        vocabulary: [VocabularyEntry],
        rules: [CorrectionRule]
    ) -> CorrectionOutcome {
        var changes: [CorrectionChange] = []
        var result = text

        if !rules.isEmpty {
            result = applyRules(to: result, rules: rules, changes: &changes)
        }
        if !vocabulary.isEmpty {
            result = applyVocabulary(to: result, vocabulary: vocabulary, changes: &changes)
        }

        return CorrectionOutcome(text: result, changes: changes)
    }

    /// Whether the vocabulary pass alone already turns `match` into
    /// `replacement` — in which case a learned rule adds nothing but
    /// exact-match false-positive risk.
    ///
    /// Deliberately runs the real corrector rather than calling `isFuzzyMatch`
    /// directly: that way it honours the single-word `CommonWords` guard (so
    /// rules that *are* needed get kept), best-match selection between similar
    /// terms, and exact-normalized multi-word joins that fuzzy matching can
    /// never reach. It cannot drift from the corrector because it is the
    /// corrector.
    public func vocabularyAlreadyProduces(
        _ replacement: String,
        from match: String,
        vocabulary: [VocabularyEntry]
    ) -> Bool {
        guard !vocabulary.isEmpty else { return false }
        return correct(match, vocabulary: vocabulary, rules: []).text == replacement
    }

    // MARK: - Pass 1: learned rules

    private func applyRules(
        to text: String,
        rules: [CorrectionRule],
        changes: inout [CorrectionChange]
    ) -> String {
        let byMatch = Dictionary(
            rules.filter(\.enabled).map { ($0.match, $0) },
            uniquingKeysWith: { a, b in a.hitCount >= b.hitCount ? a : b }
        )
        guard !byMatch.isEmpty else { return text }

        let tokens = Self.wordTokens(in: text)
        var replacements: [Replacement] = []
        var claimed: [Range<Int>] = []

        for window in Self.windows(over: tokens, in: text) {
            guard !Self.overlapsAny(window.span, claimed) else { continue }
            let key = window.words.joined(separator: " ").lowercased()
            let original = String(text[window.range])
            // "Dev4's forest" (12-04): match a possessive on its stem and put
            // the "'s" back, as the vocabulary pass does. Not when the stem
            // is an everyday word, where "'s" is usually "is" ("it's").
            var possessive: String?
            let rule: CorrectionRule
            if let exact = byMatch[key] {
                rule = exact
            } else if let suffix = Self.possessiveSuffix(of: original),
                      let stemRule = byMatch[String(key.dropLast(suffix.count))],
                      let lastWord = window.words.last,
                      !CommonWords.top.contains(Self.normalize(String(lastWord.dropLast(suffix.count)))) {
                rule = stemRule
                possessive = suffix
            } else {
                continue
            }

            var replacement = rule.replacement
            // Preserve sentence-initial capitalization, but only when the
            // replacement carries no intentional casing of its own.
            if replacement == replacement.lowercased(),
               let first = original.first, first.isUppercase,
               Self.isSentenceStart(window.range.lowerBound, in: text) {
                replacement = replacement.prefix(1).uppercased() + replacement.dropFirst()
            }
            replacement += possessive ?? ""
            // A no-op still claims its span (matching applyVocabulary) so
            // an inner single-word rule can't re-match a fragment of a
            // wider window that resolved to the original text.
            guard replacement != original else {
                claimed.append(window.span)
                continue
            }

            replacements.append(Replacement(range: window.range, span: window.span, text: replacement))
            claimed.append(window.span)
            changes.append(CorrectionChange(original: original, corrected: replacement, origin: .rule(rule.id)))
        }

        return Self.applying(replacements, to: text)
    }

    // MARK: - Pass 2/3: vocabulary matching + casing

    private struct VocabCandidate {
        let entry: VocabularyEntry
        let normalized: String
        let phoneticKey: String
        let displayTerm: String
    }

    private func applyVocabulary(
        to text: String,
        vocabulary: [VocabularyEntry],
        changes: inout [CorrectionChange]
    ) -> String {
        var byNormalized: [String: VocabCandidate] = [:]
        var fuzzyCandidates: [VocabCandidate] = []
        var vocabTermsLowercased: Set<String> = []

        for entry in vocabulary {
            let term = entry.term.trimmingCharacters(in: .whitespaces)
            guard !term.isEmpty else { continue }
            let display = entry.category == .acronym ? term.uppercased() : term
            let normalized = Self.normalize(term)
            guard !normalized.isEmpty else { continue }
            let candidate = VocabCandidate(
                entry: entry,
                normalized: normalized,
                phoneticKey: Self.phoneticKey(normalized),
                displayTerm: display
            )
            if byNormalized[normalized] == nil {
                byNormalized[normalized] = candidate
            }
            if normalized.count >= Self.minFuzzyLength {
                fuzzyCandidates.append(candidate)
            }
            vocabTermsLowercased.insert(term.lowercased())
        }
        guard !byNormalized.isEmpty else { return text }

        let tokens = Self.wordTokens(in: text)
        var replacements: [Replacement] = []
        var claimed: [Range<Int>] = []

        for window in Self.windows(over: tokens, in: text) {
            guard !Self.overlapsAny(window.span, claimed) else { continue }

            let original = String(text[window.range])
            let isSingleWord = window.words.count == 1
            // Match a possessive on its stem and put the "'s" back:
            // "Kalpesh's" normalizes to "kalpeshs", one edit from "kalpesh",
            // and was being rewritten to plain "Kalpesh".
            let possessive = isSingleWord && byNormalized[Self.normalize(original)] == nil
                ? Self.possessiveSuffix(of: original) : nil
            let stem = possessive.map { String(original.dropLast($0.count)) } ?? original
            let candidateNorm = Self.normalize(stem)
            guard candidateNorm.count >= 2 else { continue }

            var matched: VocabCandidate?

            if let exact = byNormalized[candidateNorm] {
                // Exact after normalization (case/spacing/punctuation only).
                // Guard single common words; multi-word joins are safe.
                if !(isSingleWord && CommonWords.contains(candidateNorm)),
                   !Self.isOrdinaryPhrase(window.words, joinedInto: exact.displayTerm) {
                    matched = exact
                }
            } else if candidateNorm.count >= Self.minFuzzyLength,
                      !vocabTermsLowercased.contains(stem.lowercased()),
                      // A window that already holds a correctly spelled term
                      // is that term plus a neighbour, not a misspelling:
                      // "Rodney in" is 2 edits from "rodney", and matching it
                      // deletes the "in".
                      !(!isSingleWord && window.words.contains { byNormalized[Self.normalize($0)] != nil }),
                      !(isSingleWord && CommonWords.containsOrInflection(candidateNorm)),
                      // "flagged one good paper wrongly" → "Wrangler" (12-09):
                      // an English adverb built on an English word is never
                      // a misspelt name.
                      !(isSingleWord && Self.isEnglishAdverb(candidateNorm)),
                      // A window that starts or ends with an everyday word is
                      // a word plus its neighbour: "Kalpash a" → "Kalpesh"
                      // ate the "a", "a pattern" → "Apatin" (10-29, 11-10).
                      // Split misspellings ("dev smal", "Harnad h") have no
                      // such edge.
                      !(!isSingleWord && Self.hasEverydayEdgeWord(window.words)),
                      !(isSingleWord && Self.followsNameModifier(window, tokens: tokens, in: text)) {
                // Fuzzy: phonetic key, length, and edit distance must all be close.
                // A long single word that isn't English may also differ in
                // its last consonant: "DataVic" for Datavid, "Funicam" for
                // Funicamp, "Gravitom" for Graviton.
                let looseEnding = isSingleWord
                    && candidateNorm.count >= Self.minLooseEndingLength
                    && !EnglishDictionary.shared.contains(candidateNorm)
                var best: (candidate: VocabCandidate, distance: Int)?
                for candidate in fuzzyCandidates
                where Self.isFuzzyMatch(candidateNorm, candidate.normalized, looseEnding: looseEnding)
                    // "check on" is one edit from checkIn, "app is" from
                    // APIs: ordinary words joined into one term, the same
                    // guard the exact branch has.
                    && !Self.isOrdinaryPhrase(window.words, joinedInto: candidate.displayTerm) {
                    let distance = Self.fuzzyDistance(candidateNorm, candidate.normalized)
                    if distance < (best?.distance ?? .max) {
                        best = (candidate, distance)
                    }
                }
                matched = best?.candidate
            }

            guard let matched, matched.displayTerm != stem else {
                // Identical text still claims the span so sub-windows of a
                // correct multi-word term aren't re-matched piecemeal.
                if let m = matched, m.displayTerm == stem {
                    claimed.append(window.span)
                }
                continue
            }

            // Preserve sentence-initial capitalization for terms with no
            // intentional casing of their own (e.g. "prescribers"), matching
            // the rule pass. Only at a sentence start: mid-sentence "Dev Full"
            // must become the stored "dev-full", not "Dev-full". Terms with
            // deliberate casing (MarkLogic, SPARQL, names) are left exactly
            // as stored.
            var replacement = matched.displayTerm
            if replacement == replacement.lowercased(),
               let first = original.first, first.isUppercase,
               Self.isSentenceStart(window.range.lowerBound, in: text) {
                replacement = replacement.prefix(1).uppercased() + replacement.dropFirst()
            }
            replacement += possessive ?? ""

            // Sentence-initial re-capitalization can round-trip back to the
            // original (e.g. "Prescribers" → "prescribers" → "Prescribers");
            // that's a no-op, so claim the span but record nothing.
            guard replacement != original else {
                claimed.append(window.span)
                continue
            }

            replacements.append(Replacement(range: window.range, span: window.span, text: replacement))
            claimed.append(window.span)
            changes.append(CorrectionChange(original: original, corrected: replacement,
                                            origin: .vocabulary(matched.entry.id)))
        }

        return Self.applying(replacements, to: text)
    }

    // MARK: - Tokenization & windows

    private struct WordToken {
        let word: String
        let range: Range<String.Index>
        let span: Range<Int>  // UTF-16 offsets, for cheap overlap checks
    }

    private struct Window {
        let words: [String]
        let range: Range<String.Index>
        let span: Range<Int>
        let tokenIndex: Int  // index of the window's first token
    }

    private struct Replacement {
        let range: Range<String.Index>
        let span: Range<Int>
        let text: String
    }

    // Unicode letters/digits, not just ASCII — "François" must stay one
    // token or no multi-word window can ever span it.
    private static let wordRegex = try! NSRegularExpression(pattern: "[\\p{L}\\p{N}']+")

    private static func wordTokens(in text: String) -> [WordToken] {
        let ns = text as NSString
        let matches = wordRegex.matches(in: text, range: NSRange(location: 0, length: ns.length))
        return matches.compactMap { match in
            guard let range = Range(match.range, in: text) else { return nil }
            return WordToken(
                word: String(text[range]),
                range: range,
                span: match.range.location..<(match.range.location + match.range.length)
            )
        }
    }

    /// The "'s" ending of a possessive word, if it has one and a stem of at
    /// least 2 characters. Only the straight apostrophe: the word regex
    /// splits on a curly one, so "Kalpesh’s" never reaches here as one word.
    private static func possessiveSuffix(of word: String) -> String? {
        for suffix in ["'s", "'S"] where word.hasSuffix(suffix) && word.count >= suffix.count + 2 {
            return suffix
        }
        return nil
    }

    /// Whether `index` starts a sentence: start of text, or the previous
    /// non-space character ends a sentence or a line.
    static func isSentenceStart(_ index: String.Index, in text: String) -> Bool {
        guard let previous = text[..<index].last(where: { $0 != " " && $0 != "\t" }) else { return true }
        return ".?!\n".contains(previous)
    }

    /// Whether `words` is plain English that only collides with a one-word
    /// vocabulary term when its spaces are removed: "Check in the SDK" must
    /// not become "checkIn the SDK". Every word has to be in the frequency
    /// list (`top`, not the domain stoplist, so "mark logic" still joins),
    /// and a term stored with its own spaces ("Trust Signals") is a recasing,
    /// not a join.
    private static func isOrdinaryPhrase(_ words: [String], joinedInto term: String) -> Bool {
        guard words.count > 1, !term.contains(where: \.isWhitespace) else { return false }
        return words.allSatisfy { CommonWords.top.contains(normalize($0)) }
    }

    /// "wrongly", "quickly": an `-ly` word in the dictionary whose stem is
    /// too.
    static func isEnglishAdverb(_ word: String, dictionary: EnglishDictionary = .shared) -> Bool {
        guard word.count >= 6, word.hasSuffix("ly") else { return false }
        let stem = String(word.dropLast(2))
        return dictionary.contains(word) && dictionary.contains(stem)
    }

    private static func hasEverydayEdgeWord(_ words: [String]) -> Bool {
        guard let first = words.first, let last = words.last else { return false }
        return CommonWords.top.contains(normalize(first)) || CommonWords.top.contains(normalize(last))
    }

    /// Whether the word before `window` is a name or acronym modifier ("CTS
    /// query", "Cypher query"), making the window's word a compound head noun
    /// rather than a misspelling. Modifier = all-caps (2+ letters, sentence
    /// start or not), or capitalised and not sentence-initial. A sentence end
    /// between the two breaks the link: "L2. Jayender's" is a new sentence,
    /// not a compound (12-08).
    private static func followsNameModifier(_ window: Window, tokens: [WordToken], in text: String) -> Bool {
        guard window.tokenIndex > 0 else { return false }
        let previous = tokens[window.tokenIndex - 1]
        if text[previous.range.upperBound..<window.range.lowerBound].contains(where: { ".?!".contains($0) }) {
            return false
        }
        let word = previous.word
        if word.count >= 2, word.contains(where: \.isLetter), word == word.uppercased() {
            return true
        }
        guard word.first?.isUppercase == true else { return false }
        let before = text[..<previous.range.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = before.last else { return false }
        return !".?!".contains(last)
    }

    /// All n-gram windows, widest first, whose words are separated by
    /// whitespace only (never across punctuation).
    private static func windows(over tokens: [WordToken], in text: String) -> [Window] {
        var result: [Window] = []
        for n in stride(from: maxWindow, through: 1, by: -1) {
            guard tokens.count >= n else { continue }
            for start in 0...(tokens.count - n) {
                let slice = tokens[start..<(start + n)]
                if n > 1 {
                    var contiguous = true
                    for (a, b) in zip(slice, slice.dropFirst()) {
                        let between = text[a.range.upperBound..<b.range.lowerBound]
                        if !between.allSatisfy(\.isWhitespace) { contiguous = false; break }
                    }
                    guard contiguous else { continue }
                }
                guard let first = slice.first, let last = slice.last else { continue }
                result.append(Window(
                    words: slice.map(\.word),
                    range: first.range.lowerBound..<last.range.upperBound,
                    span: first.span.lowerBound..<last.span.upperBound,
                    tokenIndex: start
                ))
            }
        }
        return result
    }

    private static func overlapsAny(_ span: Range<Int>, _ claimed: [Range<Int>]) -> Bool {
        claimed.contains { $0.overlaps(span) }
    }

    /// Applies replacements back-to-front so earlier ranges stay valid.
    private static func applying(_ replacements: [Replacement], to text: String) -> String {
        var result = text
        for replacement in replacements.sorted(by: { $0.span.lowerBound > $1.span.lowerBound }) {
            result.replaceSubrange(replacement.range, with: replacement.text)
        }
        return result
    }

    // MARK: - String metrics

    /// Lowercased alphanumerics only — spacing, hyphens, apostrophes, case
    /// all collapse ("Mark Logic" and "MarkLogic" both → "marklogic").
    static func normalize(_ text: String) -> String {
        // Fold diacritics so "renee" (what Whisper writes) matches vocab
        // "Renée" in both the exact-normalized and phonetic paths.
        let folded = text.folding(options: .diacriticInsensitive, locale: Locale(identifier: "en_US_POSIX"))
        return String(folded.lowercased().unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) })
    }

    /// Compact phonetic key over a normalized (lowercase alnum) string:
    /// maps confusable consonants together, drops vowels after the first
    /// character, collapses runs. "sparql" and "sparkle" both → "sprkl".
    static func phoneticKey(_ normalized: String) -> String {
        let mapped = normalized.replacingOccurrences(of: "ph", with: "f")
        let consonantMap: [Character: Character] = ["q": "k", "c": "k", "z": "s", "x": "k"]
        var out: [Character] = []
        for (i, ch) in mapped.enumerated() {
            let c = consonantMap[ch] ?? ch
            if i == 0 {
                out.append(c)
            } else if !"aeiouhwy".contains(c) {
                if out.last != c { out.append(c) }
            }
        }
        return String(out)
    }

    /// Whether two normalized (lowercase alnum) strings are close enough to
    /// treat as the same fuzzy-matched term: same phonetic key, similar
    /// length, and low edit-distance ratio. Shared by the corrector, the
    /// vocabulary ranker, and LLM context filtering so all three apply the
    /// same false-positive guards.
    static func isFuzzyMatch(_ a: String, _ b: String, looseEnding: Bool = false) -> Bool {
        guard a.count >= minFuzzyLength, b.count >= minFuzzyLength else { return false }
        guard abs(a.count - b.count) <= maxFuzzyLengthDiff else { return false }
        guard phoneticKey(a) == phoneticKey(b)
            || phoneticKey(droppingNonRhoticR(a)) == phoneticKey(droppingNonRhoticR(b))
            || (looseEnding && min(a.count, b.count) >= minLooseEndingLength
                && keysDifferOnlyAtEnd(phoneticKey(a), phoneticKey(b)))
        else { return false }
        let ratio = Double(fuzzyDistance(a, b)) / Double(max(a.count, b.count))
        return ratio <= maxFuzzyRatio
    }

    /// Edit distance for fuzzy matching: the smaller of the plain distance
    /// and the distance with non-rhotic r's dropped from both sides, so an
    /// unspoken r costs nothing ("hanad" vs "harnadh" is 1, not 2). Short
    /// words get the plain distance only: "base" is one edit from "bashe"
    /// ("Basher" without its r) but is never a misheard "Basher".
    static func fuzzyDistance(_ a: String, _ b: String) -> Int {
        let plain = damerauLevenshtein(a, b)
        guard min(a.count, b.count) >= minNonRhoticLength else { return plain }
        return min(plain, damerauLevenshtein(droppingNonRhoticR(a), droppingNonRhoticR(b)))
    }

    /// Words need this many letters before their last consonant may differ.
    static let minLooseEndingLength = 6

    /// Same key apart from the final consonant: changed ("dtvk"/"dtvd") or
    /// dropped ("fnkm"/"fnkmp"). The shared part must be 3+ consonants.
    static func keysDifferOnlyAtEnd(_ a: String, _ b: String) -> Bool {
        let (short, long) = a.count <= b.count ? (a, b) : (b, a)
        if long.count == short.count + 1 { return short.count >= 3 && long.hasPrefix(short) }
        guard long.count == short.count, short.count >= 4 else { return false }
        return short.dropLast() == long.dropLast()
    }

    /// Both strings need at least this many characters before an unspoken
    /// r is forgiven in `fuzzyDistance`.
    static let minNonRhoticLength = 5

    /// Drops each "r" that follows a vowel and isn't followed by one. In a
    /// non-rhotic (e.g. British) accent that r isn't spoken, so Whisper
    /// writes "Balvinder" as "Belvinda" and "Harnadh" as "Hanad".
    static func droppingNonRhoticR(_ normalized: String) -> String {
        let vowels: Set<Character> = ["a", "e", "i", "o", "u", "y"]
        let chars = Array(normalized)
        var out: [Character] = []
        out.reserveCapacity(chars.count)
        for (i, ch) in chars.enumerated() {
            if ch == "r", i > 0, vowels.contains(chars[i - 1]),
               i + 1 == chars.count || !vowels.contains(chars[i + 1]) {
                continue
            }
            out.append(ch)
        }
        return String(out)
    }

    /// Damerau-Levenshtein (optimal string alignment) distance.
    static func damerauLevenshtein(_ a: String, _ b: String) -> Int {
        let s = Array(a), t = Array(b)
        if s.isEmpty { return t.count }
        if t.isEmpty { return s.count }

        var previous2 = [Int](repeating: 0, count: t.count + 1)
        var previous = Array(0...t.count)
        var current = [Int](repeating: 0, count: t.count + 1)

        for i in 1...s.count {
            current[0] = i
            for j in 1...t.count {
                let cost = s[i - 1] == t[j - 1] ? 0 : 1
                current[j] = Swift.min(
                    previous[j] + 1,        // deletion
                    current[j - 1] + 1,     // insertion
                    previous[j - 1] + cost  // substitution
                )
                if i > 1, j > 1, s[i - 1] == t[j - 2], s[i - 2] == t[j - 1] {
                    current[j] = Swift.min(current[j], previous2[j - 2] + 1)  // transposition
                }
            }
            (previous2, previous, current) = (previous, current, previous2)
        }
        return previous[t.count]
    }
}
