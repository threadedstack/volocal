# M02 MoodTagParser evidence

Implemented: `Volocal/Pipeline/MoodTagParser.swift` (`ParsedChunk`, `MoodTagParser` with `feed`/`finish`/`resetForNewTurn(expectTag:prefilled:)`), `Mood.isExactPrefix` (Face/Mood.swift), bracket stripping in `TTSText.normalize` (R2 item 2), harness `parse_test{text,chunking,expectTag,prefilled}`, tests in `VolocalTests/MoodTagParserTests.swift`.

## Results (iPhone 13 Pro Max)
- `scripts/device.sh test -only-testing:VolocalTests/MoodTagParserTests`: 25 tests, 0 failures. Every case also runs at chunk sizes 1/2/3/5/7 and at every two-chunk split point.
- Full `-only-testing:VolocalTests`: 270 tests, 0 failures (`full-unit-tests.log`).
- `deploy`, then `cmd parse_test` with text `[mood:happy:3]Great! Well [mood:sad]actually no.` and chunking `[1]`, `[5]`, `[1000]`: the three outputs have identical events
  `[{happy,3},{text:"Great! Well"},{sad,2},{text:" actually no."}]` (superseded by the review-fix run; clean = `Great! Well actually no.`) (`A-M02-parse.json`, `M02-parse-{1,5,1000}.json`; the space before the tag is stripped).
- No adjacent space (`...Well[mood:sad]actually...`): text byte-exact, same events (`M02-parse-nospace.json`).
- Edge run (`M02-parse-edge.json`): `**[mood: happy]** Hi [sic] [1] [ok] [maybe] [mood:sa` gives `happy` + text `Hi [sic] [1] [ok] [maybe]`; the unterminated `[mood:sa` is dropped and logged (`log-excerpt.txt`: `[mood.parse] dropped unterminated tag`). `ttsText` shows TTS input has no brackets.

## Design notes / deviations
- Hold limit is 40 chars at start and mid-stream (the plan's 32 at start folded into one constant).
- `(mood: sad)` parenthesised form is also consumed (R1 malformed list); bare `[word]` only for exact name/alias.
- Whitespace around a removed tag collapses to one separator (the whitespace before the tag, else after) kept only when text continues on both sides (see Review fixes).
- `TTSText.normalize` now removes `[...]` spans and any lone `[`/`]`. `*...*` span removal is left to M03 as the plan states.
- Pure logic, so no screenshot applies; no UI change.

## Review fixes
Re-run on the iPhone after the fixes: `MoodTagParserTests` 32/32, full `VolocalTests` 277/277 (`full-unit-tests.log`; one earlier full run hit a timing flake in `LocalProviderTests.testLateSwapRaceNeverHoldsTwoContextsAndNewestWins`, unrelated to M02, passing on re-run). After `deploy`, `parse_test` for chunking `[1]`, `[5]`, `[1000]` gives identical events and `clean` = `Great! Well actually no.` (`A-M02-parse.json`, `M02-parse-*.json`); no-space/paragraph run keeps `I think\n\nso`; edge run keeps `[sic] [1] [ok] [maybe] [default]` as text.

| # | Finding | Verdict | Resolution |
|---|---|---|---|
| 1 | Whitespace both sides of a tag dropped, words glue (`Wellactually`) | REAL (major) | One boundary separator kept (whitespace before the tag, else after) when text exists on both sides; it is prepended to the next `.text` chunk. Tests: `testSeparatorSurvivesAroundTag` (joined text, chunk sizes 1/3/1000, newlines), `testNoSeparatorBeforeLeadingOrAfterTrailingTag`. |
| 2 | Unbounded whitespace hold | REAL | Cap `maxWS` = 64: neutral mood + the whitespace are released. `testWhitespaceOnlyStreamIsCapped`. Trailing whitespace after a tag at end of stream is intentionally dropped (nothing follows to separate). |
| 3 | Bare `[word]` eats ordinary-word aliases | REAL | `Mood.resolveBare` = canonical names + aliases minus `Mood.bareDenied` (none, default, normal, calm, fun, ...); `[mood:calm]` still resolves. Each bare consume is logged. `testOrdinaryWordsAreNotBareTags`. |
| 4 | Wrapper-star accounting eats a real `*` | REAL | Closing stars consumed only when their run equals the opening run (`closeLength`); skipStars removed. `testWrapperStarsOnlyWhenBalanced`. |
| 5 | End-of-stream drop of `(m`/`[m`; dead `dropOrNone` | REAL | Policy: cut `[m`/`[mo`/`[moo` dropped (truncated tag), cut `(m..` and lone `[` / `(` kept as text. `dropOrNone` removed. `testTrailingLoneBracketsAreText`. |
| 6 | TTSText speaks partial tag / deletes legit bracketed text | REAL | `normalize` removes `[mood...]`, a trailing partial `[m|mo|moo|mood...`, and bare mood-name spans; other bracketed text keeps its words and loses only the brackets (`[sic]` -> `sic`). Documented in initial-spec.md. |
| 7 | Weak tests | REAL | Removed dead `maxTokensCut`; `testHoldNeverExceedsLimit` now measures held chars; added `testLongPlainStreamHasNoLatency` (200 chunks). Glue behaviour is now fixed, not just documented. |
