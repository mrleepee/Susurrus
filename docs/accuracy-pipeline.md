# Transcription Accuracy Pipeline — Reference

How Susurrus turns raw Whisper output into accurate text, and how it learns
from you. Layers are ordered by cost: the free deterministic work always
runs; the LLM is optional polish.

```
audio ──► streaming preview (no prompt tokens — latency)
      │      └── overlay shows corrected confirmed text live
      ──► final whole-buffer decode
      │      promptTokens = 48-token budget, relevance-ranked   (Layer 0)
      ──► deterministic corrector                                (Layer 1, always-on, ~0ms)
      ──► spoken formatting: slash commands, lists               (Layer 1.2, on by default)
      ──► casing suggestions, offered not applied                (Layer 1.5, panel only)
      ──► optional LLM polish, guarded                           (Layer 2, opt-in)
      │      └── corrector re-applied to LLM output
      ──► clipboard / history
user edits (History) ──► rules + vocab promotion + usage stats (Layer 3)
```

## Layer 0 — Relevance-ranked ASR bias

`VocabularyRanker` composes `DecodingOptions.promptTokens` **at stop time**,
not session start, using the streaming preview text:

1. **Evidenced terms** — vocab terms exact- or phonetically-present in the
   preview. A phonetic-but-wrong hit ("sparkle" when SPARQL is in vocab)
   ranks highest: that's precisely when biasing the final decode matters.
   Ties break by usage count, then alphabetically (reproducible packing).
2. **Context terms** — proper nouns from recent dictation history
   (`TranscriptionHistoryManager.recentBiasTerms`), so "what have I been
   talking about lately" needs no setup from the user. Extraction is
   shared in `ProperNoun.extractBiasTerms` (CamelCase / ALLCAPS /
   capitalized-uncommon, sentence-initial words excluded).
   Ordinary English that Whisper Title-Cased is rejected here by
   `ProperNoun.ordinaryWordExclusion` — without it the capital survives into
   approved history, gets scraped as a proper noun, and the prompt then teaches
   Whisper to repeat it, while Layer 1.5 flags the same word for lowercasing.
   Measured 2026-07-31: `Document` held 9 of 14 prompt slots on the same day
   `CasingProfile` suggested `Document→document`. See
   [SPEC-prompt-bias-composition.md](SPEC-prompt-bias-composition.md).
3. **Newly learned terms** — a bounded head start for terms just added
   (`graceWindow` 14 days, only while `useCount < graceUseThreshold`, at most
   `maxGraceTerms` slots). Tier 4 sorts by `useCount`, which is
   rich-get-richer: a term you just taught starts at zero and loses every slot
   to terms Whisper already handles. Measured 2026-07-29, "Posthog" reached
   the prompt 0 times in the days after it was learned while "MarkLogic"
   (24 uses, 0 repairs) held a slot on 193 of 260 stops. A term is most likely
   to be said again right after you say it. Terms leave the tier on their own,
   by being used or by aging out; `runCreatedAtBackfill` stamps `createdAt` on
   pre-existing entries once, inferring it from `lastUsedAt` only for entries
   still under the use threshold.
4. **Evergreen fill** — remaining vocab by usage, then category priority.

Terms pack whole into the 48-token budget (`maxPromptTokens`); a term that
doesn't fit is skipped, never truncated mid-token. The streaming preview
decode stays prompt-free — prefill on every realtime pass is what made
uncapped vocab cost seconds.

The budget is the binding constraint, not the vocabulary size: across 260
stops the prompt ran 47–48/48 tokens every time, admitting 13–15 terms out of
33–55 candidates. Roughly two thirds of candidates are dropped on every
dictation, which is why tier order decides whether biasing helps.

## Layer 1 — Deterministic corrector (`TranscriptCorrector`)

Runs on every final transcript, and on the *confirmed* portion of the live
preview. Three passes:

1. **Learned rules** — exact n-gram (≤3 words) replacements from
   `CorrectionLearningManager.activeRules()`, longest-match-first,
   sentence-initial capitalization preserved.
2. **Vocabulary matching** — exact-normalized joins ("mark logic" →
   "MarkLogic", "sparql" → "SPARQL") and fuzzy hits ("sparkle" → "SPARQL",
   "susurus" → "Susurrus") via `isFuzzyMatch`: same phonetic key, length
   difference ≤ 2, Damerau-Levenshtein ratio ≤ 0.3, both sides ≥ 4 chars.
3. **Casing enforcement** — falls out of pass 2; acronym category forces
   uppercase.

False-positive guards: `CommonWords.top` (frequency list — never fuzzy-
rewrite a common English word) plus `CommonWords.domainStoplist` (explicit
fragments of multi-word vocab terms, e.g. "mark", "logic"). Multi-word
joins that normalize exactly to a vocab term bypass the guard by design.

Two multi-word exceptions, both from production false fires:

- A fuzzy window is skipped when one of its words already *is* a vocabulary
  term. "Rodney in" is 2 edits from "rodney", and matching it deleted the
  "in" (6 cases, all approved in the panel without being noticed).
- An exact join is skipped when every word is in `CommonWords.top` and the
  term is stored as one word: "Check in the SDK" must not become "checkIn
  the SDK". `domainStoplist` words don't count, so "mark logic" still joins,
  and a term stored with spaces ("Trust Signals") is still recased. The
  fuzzy branch has the same guard: "check on" is one edit from `checkIn`,
  "app is" from `APIs`.
- A multi-word fuzzy window whose first or last word is in
  `CommonWords.top` is skipped: "Kalpash a" is a name plus "a", not a
  split misspelling ("dev smal" and "Harnad h" still join). "letter" is in
  the list because "the I N E letter" became "the I N El Tarter".
- A long single word (6+ letters, not in the system word list) may differ
  from a term in its last consonant: "DataVic" → Datavid, "Funicam" →
  Funicamp. Only the corrector allows this; the ranker and LLM filter keep
  the strict match.
- A single `-ly` word that is in the system word list, with a stem that is
  too, is never fuzzy-matched: "wrongly" is not "Wrangler".
- A single word right after an acronym or capitalised word is a compound
  head ("CTS query") and isn't fuzzy-matched, unless a `.`/`?`/`!` sits
  between them: "L2. Jayender's" → "L2. Jayendra's".

A possessive is matched on its stem and keeps its `'s` ("Kalpash's" →
"Kalpesh's", never "Kalpesh"). Learned rules do the same when no rule
matches the whole word ("Dev4's" → "dev-full's"), except on an everyday
stem, where `'s` is usually "is" ("it's"). A lowercase term is capitalised only at a
sentence start, so mid-sentence "Dev Full" becomes the stored "dev-full".

Before the corrector, `TextNormalizer` fixes what Qwen3-ASR writes the same
wrong way every time, with no vocabulary involved:
- "U.K."/"U K."/"U.S." → "UK"/"US", keeping the final dot only where it also
  ends the sentence.
- Han/Kana/Hangul runs are removed ("we应该put" → "we put") and logged at
  decode time.
- Split contractions are rejoined ("don''t", "it' s", "don'. T"), and a
  comma or stop inside a word is removed when the result is a word ("run,s",
  "buildin.g"). A curly apostrophe or acute accent between letters becomes a
  straight apostrophe ("Let´s" → "Let's").
- Hesitation punctuation goes: "I, don't", ". .", and a full stop before a
  lowercase word ("to be. published"), or after a word no sentence ends on
  ("but. I do want"), but not before a lowercase "i" ("implementation. i
  thought" keeps its stop, then "i" → "I"). A bare "I." before an everyday word is a pause too
  ("I. Don't know" → "I don't know"), but not after a single letter or a
  capitalised word ("A P I. Table", "War I. The"). A lone "i" becomes "I".
- Glued words are split: "andI", "don'tthink". Spoken file names join:
  "settings dot json" → "settings.json".
- Function words capitalised mid-sentence ("we have Our data", "I Can do",
  "be As real", "query, Which has") are lowercased, unless next to another capitalised word (a title). A
  word capitalised only because it starts the sentence doesn't count
  ("It Could be" → "It could be"; "Game Of Thrones" stays).
- Immediate repeats collapse ("I I", "with the with the"), except doubles
  that are normal English ("had had", "bye bye") and numbers. "is is"
  collapses ("the idea here is is that") except after a pronoun or in a
  sentence with a clause word before it ("what it is is", "how the
  plan is is").
- Spoken numbers become digits when they are compound, 10 or more, or
  before a plural unit; "percent" becomes "%"; a 1–2 letter acronym joins
  the number ("EC two" → "EC2", "BM twenty five" → "BM25"). "one", numbers
  that start a sentence, and number words that don't form one number
  ("seven thirty") stay as words. A range whose first number starts the
  sentence stays in words on both sides ("Twenty-five to thirty minutes").
  Ordinals after a tens word become digits ("twenty-fourth" / "twenty
  fourth" → "24th"; spaced "twenty second" stays, as it is usually a
  duration). A number read digit by digit becomes one number: three
  single digits ("one five one" → "151") or a digit and a tens word of 60+
  ("one eighty" → "180", "one seventy five" → "175"). Tens below 60 could
  be a time ("seven thirty"), and longer digit strings stay words, as does
  counting up ("one two three etc"). Digit strings convert even at a
  sentence start ("One four five is" → "145 is").
- "C plus plus" → "C++" (and "plus" is not collapsed as a repeat).
- A comma glued to a word ("it,And") gets a space.
- Capitals ending a lower-case word ("binaURAL" → "binaural"): two or more
  lower-case letters then three or more capitals. OS names (macOS) and
  acronym tails (webRTC, restAPI) stay.

`Qwen3OutputGuard` checks each Qwen decode: if the output is the context
list echoed back, or a clip over 30 s came out under 40% of the Whisper
preview's length (counted without Whisper's `<|…|>` tokens), it decodes
again without context; if that is still bad, the Whisper final decode is
used.

The learner normalises the raw text before comparing it with an edit, so
none of this is learned as a user correction, and the eval scorer turns
every spoken number into digits on both sides.

The ranker leaves out vocabulary terms that are everyday words (`It's`,
`He's`), maps a recent-history term to the vocabulary casing ("Sfn" →
SFN), and drops one that is a near miss of a vocabulary term ("Marlogic").
Recent-history terms need two dictations and go out in their usual casing.
A History re-edit is diffed from the stored text, not `rawText`: the
review-panel edit was already recorded once, and diffing from raw counted it
again on every re-edit ("the mall" → "them all" activated after one real
edit). The same save updates the matching unverified eval clip's
reference, when recordings are kept.
The learner skips edits where both sides are common words (`they` → `I`),
and never mints a rule whose match is a vocabulary term (`Niko` →
`explainer` would have rewritten a friend's name after a second sighting).

That bypass is a **guarantee, not an incidental detail**: the `CommonWords`
check in `applyVocabulary` is gated on `isSingleWord`, which is what makes
"mark logic" → "MarkLogic" work with no rule involved. Layer 3 relies on
it to suppress redundant rules and to require corroboration for every
multi-word rule, so it is pinned by a corrector-level test.

## Layer 1.2 — Spoken formatting (`SpokenFormatter`)

Turns spoken structure into written structure, after the corrector so
learned rules still match the words they were learned from. Two passes,
each with its own toggle in Preferences → General → Spoken Formatting:

- **Slash commands.** "slash autopilot" → `/autopilot`. Names come from
  `SlashCommandCatalog`: Claude Code's built-ins plus `~/.claude/commands`,
  `~/.claude/skills` (directory and frontmatter `name:`) and installed
  plugins, read on each stop (~4 ms). The longest run of up to four words
  that normalizes to a known name wins, so "slash code review" →
  `/code-review` and "slash auto pilot" → `/autopilot`. An unknown word
  attaches only if it isn't common English, so "slash the budget" stays.
- **Lists.** Numbered (`1.`), lettered sub-items (`   a.`), outline (`0.1`)
  and "bullet point" (`- `) runs. A list needs at least two markers in
  order, each with content, opened at the start of the text or after a full
  stop. Spoken number words must be set off by punctuation or a cue word
  (number / point / item / step), which is what keeps "One, two, three",
  "two or three people" and "One thing that comes up" as prose.

Parakeet writes markers as digits ("1. Fix the parser. A. Handle nulls.")
and drops the punctuation entirely when there's no pause ("1 fix the parser
2 write the tests 3 ship it", "0.1 set up the repo 0.2 add the build").
Unpunctuated digit markers are accepted only as continuations, and such a
run needs three items (numbered) or an opener ending in `.1` (outline), so
"1 is down and 2 are up" and "1.2 billion …, 1.5 billion …" stay prose.
Punctuated markers are always tried first, so the "2" in "One, load 2
files. Two, …" can't take item two.

Replayed over 368 real dictations (2026-10-30), 2 changed, both correct
`/autopilot`s. The LLM route was not taken: Layer 2 never beat no-LLM on
WER, costs ~1 s, and its guardrail exists to reject structural rewrites.

## Layer 1.5 — Casing suggestions (`CasingProfile`, review panel only)

Whisper Title-Cases noun phrases it reads as names: "My Voice Dictation to
Text Project", "a Global News Application", "the Delta between the data".
Measured over 200 dictations, this is the single largest category of manual
correction — 23 of 26 case-only edits, **none of them sentence-initial**.

`CasingProfile` learns casing from the user's own approved transcripts rather
than a fixed list: if "documents" appears lowercase mid-sentence 23 times and
capitalized zero times, a mid-phrase "Documents" is almost certainly invented.
A word is flagged when it is mid-phrase, preceded by a plain word (not
punctuation), not ALL-CAPS, not in vocabulary, and seen lowercase at least
`minLowercaseSightings` times with at least `minLowercaseRatio` of sightings
lowercase. A `Word, Capital` run is skipped as a label list.

**These are offered, never applied.** Leave-one-out evaluation puts the best
achievable operating point at ~73% precision / ~42% recall, and the curve is
*flat*: raising the evidence bar from 3 to 8 sightings drops recall 46% → 19%
and buys no precision. That flatness is the finding — the residual errors are
"K Bank", "Content Stats API" and a UI button list ("we have Insert, Cancel,
Add, Copy"), real names that happen to be ordinary words. No corpus statistic
separates them. One wrong change in three is unacceptable for a silent rewrite
and fine for a chip you glance past, so the panel shows them as buttons.
Volume is about one flag per ten dictations.

Accepting a chip is an ordinary manual edit, so it feeds Layer 3 like any
other. It cannot pollute the vocabulary: the promoted form would be lowercase,
and `ProperNoun.looksLikeProperNoun` rejects that.

Why the fixed-list alternative was rejected: `CommonWords.top` covers 9 of the
23 real cases, and [CommonWords.swift](../Sources/SusurrusKit/Services/CommonWords.swift)
explicitly reserves `top` for a real frequency list, so closing the gap would
mean a domain-word treadmill.

Also considered and dropped: letting vocabulary joins span a spurious full
stop, to repair a term split by a pause. Across the same 200 dictations that
fires **zero** times — no vocabulary term was ever split that way — so it
would have been machinery with no measured demand.

## Layer 2 — LLM polish (optional)

`LLMService` providers: `local` (OpenAI-compatible — LM Studio :1234,
Ollama :11434), `cloud` (Anthropic-compatible), `auto` (local with a 2s
probe, then cloud). Default is `cloud` — legacy behaviour, no surprise
local-endpoint hang. Temperature 0 everywhere.

Context is filtered: only vocab entries evidenced in the transcript
(`llmContextString(relevantTo:)`) and Jaccard-ranked few-shot correction
pairs.

**Guardrail**: `TranscriptGuardrail.accepts` rejects output whose word-LCS
similarity to the input is < 0.5 or whose length ratio leaves [0.5, 1.6] —
an LLM that rephrases, answers, or truncates loses to the Layer 1 text,
and the user gets a notification. Accepted output is run through the
corrector again so vocabulary casing survives.

## Layer 3 — Learning loop (`CorrectionLearningManager`)

Every edit in History calls `recordCorrection(raw:edited:)`:

- **LCS word alignment** of raw vs edited. Substitution regions (≤3 words
  per side) become `CorrectionRule`s — active after 2 sightings, or
  immediately when the replacement is a known vocab term / proper noun
  **and the match is a single word**.
- **Vocabulary first.** Before minting a rule, the learner asks
  `TranscriptCorrector.vocabularyAlreadyProduces` whether the vocabulary
  pass alone yields the same result; if so it promotes the term and skips
  the rule, which would add only exact-match false-positive risk. The
  check runs the real corrector rather than re-implementing `isFuzzyMatch`,
  so it honours the `CommonWords` guard (rules that *are* needed survive),
  best-match selection, and multi-word joins. Suppression is self-healing:
  delete the term and the next identical edit mints the rule again.
- **Multi-word corroboration.** A multi-word match never activates on one
  sighting, whatever the replacement. `'your eyes' → 'URIs'` reached
  production this way — `isRiskyCommonPhraseMatch` requires *every* word to
  be common, and ~700 `CommonWords` entries cannot cover the tail of
  ordinary English ("eyes", "paths"). Corroboration needs no word list.
- **Case-only fixes** at aligned positions ("databid" → "DataBid") promote
  straight to vocabulary with a guessed category (ALLCAPS → acronym).
- **Promotion guards** (from production data): the promoted form must pass
  `ProperNoun.looksLikeProperNoun` (sentence-position aware — pure case
  churn from restructuring, e.g. "Voice" → "voice", is not a term), and
  must not fuzzy-match an existing vocabulary entry (no "Sussurus" beside
  "Susurrus"). A rule whose match is entirely common English words mapped
  to a *different* word ("and while" → "Anwar") never fast-path activates
  off a known replacement — it needs the second sighting. Join/casing
  fixes ("mark logic" → "MarkLogic") no longer need a rule at all; Layer 1
  pass 2 delivers them. `runLearningQualityMigration()`
  (key `learningQualityMigration3`) repairs data written before these
  guards, once — retiring vocabulary-redundant and uncorroborated
  multi-word rules, restoring the canonical app name, dropping explicit
  junk terms, and deduplicating near-identical entries. Every rule sweep
  is restricted to `.learned`; manual rules are never touched.
- **Reversals** — an edit that turns a rule's replacement back into its
  match disables that rule.

### Telemetry — four counters, two distinctions

Effectiveness was unmeasurable until 2026-07-27, which is how a layer that
had fired once in ~2,000 opportunities survived two rounds of guards.

| Counter | Means | Bumped by |
|---|---|---|
| `CorrectionRule.hitCount` | times the **user made** this edit | `addRule` merge |
| `CorrectionRule.fireCount` | times the rule **repaired** a transcript | `recordFires`, once per dictation |
| `VocabularyEntry.useCount` | sessions where the term appeared at all | `recordUsage` |
| `VocabularyEntry.fixCount` | sessions where the corrector had to **repair** it | `recordFixes` |

`hitCount` was previously displayed as "N fixes", conflating the first two.
Read the pairs together: a rule with many edits and zero fires is being
taught repeatedly and never paying off, and **high `useCount` with zero
`fixCount` is the success signal** — Whisper getting a term right unaided
because Layer 0 biased it at the source.

`CorrectionChange` carries a `CorrectionOrigin` so credit lands on the
exact rule or entry. `TranscriptCorrector` records nothing itself and must
stay that way: it runs on the ~10 Hz streaming preview, so a self-counting
corrector would inflate every figure. The app layer commits fires from the
final pass only — never the preview, never the post-LLM re-correction. Both
the direct and review-panel paths record fires and trace what the corrector
changed, so neither surface is a measurement blind spot.

### Re-measured 2026-07-29 (200 dictations, 45 rules, 33 correction sessions)

Aggregate `fireCount` across all 45 rules is **0**, and only one entry in the
whole vocabulary has ever recorded a `fixCount`. The counters are live, not
dead: that single `fixCount` is written from the call site adjacent to
`recordFires`, and every corrector change in the debug log is a vocabulary
hit, never a rule.

Only 5 of 45 rule triggers ever reappeared in raw ASR. (A naive count says 11;
six of those are rules matching the very dictation that taught them, because
`recordCorrection` runs before `history.add`. Any future analysis has to
exclude the teaching dictation.) Of the 5 genuine recurrences, 3 would have
corrupted ordinary English had the rule been active — "I can't **access** my
account", "the **right**-hand column" (the tokenizer splits on hyphens, so
`'right' → 'write'` matches), "in **your eyes**" — 1 was already repaired by
the vocabulary layer, and 1 (`'dev4' → 'dev-full'`) was a real missed fix.
The activation guards bought three prevented corruptions for one missed fix.

Meanwhile the terms carrying prompt bias are right at the source: MarkLogic
appears in raw ASR 21 times since being added with 0 repairs, URIs 8, CAS 6,
QA 5, SciFinder 4, Rodney 4 — all with `fixCount` 0.

Rules are visible and editable in **Preferences → Corrections** (toggle,
delete, add manual find→replace rules), showing edits taught and fires
delivered as separate labels.

## Concurrency

`VocabularyManager` and `CorrectionLearningManager` serialize all
load-modify-write on UserDefaults behind an `NSRecursiveLock`. Production
code must use the `.shared` singletons — separate instances on the same
keys would race despite the locks.

## Key files

| Piece | File |
|---|---|
| Corrector | `Sources/SusurrusKit/Services/TranscriptCorrector.swift` |
| Ranker | `Sources/SusurrusKit/Services/VocabularyRanker.swift` |
| Guardrail | `Sources/SusurrusKit/Services/TranscriptGuardrail.swift` |
| Learning | `Sources/SusurrusKit/Services/CorrectionLearningManager.swift` |
| Rules model | `Sources/SusurrusKit/Models/CorrectionRule.swift` |
| Word guards | `Sources/SusurrusKit/Services/CommonWords.swift` |
| Casing model | `Sources/SusurrusKit/Services/CasingProfile.swift` |
| Proper nouns | `Sources/SusurrusKit/Services/ProperNoun.swift` |
| LLM providers | `Sources/SusurrusKit/Services/LLMService.swift` |
| Stop-time tokens | `Sources/SusurrusKit/Services/StreamingTranscriptionService.swift` (`composeStopTimePromptTokens`) |
| Wiring | `Sources/Susurrus/SusurrusApp.swift` (`stopStreamingSession`) |
