# calculate: spec and plan (version 5)

## Version 5 (2026-12-28): the reference calculator is the source

The training agent published the exact definition, a 39-row table and a reference calculator on issue 1 (the code is `Volocal/Tools/Calculator/`). The user's task: "Where it differs from the exact text on issue 1, issue 1 wins." So:

- **The calculator is a port of the reference** (`read`, `solve`, `power`, `exact_or_float`, `show`), not the design of sections 4 to 8 below, which was written before the reference existed. Those sections stay only where the reference does the same; where they differ, the reference is right. The reading rules, the five error texts, the `about ` prefix, the rounding (28-digit quotient, then half up), `Clock` and `Span` are the reference's.
- **Whole numbers of any size** (`CalcInt`, 32-bit limbs) carry the exact fractions the reference computes with. The port was compared with the reference on about 300,000 random expressions (sums, percentages, clock times, hours and minutes words, `sqrt`, powers, thousands commas, the unicode operators). No difference except where the reference computes with numbers of tens of thousands of digits (for example `(1.0001^1000)^1000`).
- **The limits that keep any input from crashing or stalling the phone** are the port's only additions: a number past 131,072 bits (about 39,000 digits), a work budget of 100 million limb steps, and a nesting past 1,000 levels. A number or a budget past its limit is `number too large`; a nesting past its limit is `could not read the expression`. The reference has no such limits and crashes on the same inputs (Python's recursion and 4,300-digit limits). The expression is worked out on a thread with a 64 MB stack.
- **Where section 3 and the sections after it say something the task or the reference contradicts**, the task wins: the definition text is the task's; the result line is `{"result": "..."}` or `{"error": "..."}` as in the table; `7^40 / 7^38` is `number too large` in the reference (its `power` rejects an exponent whose result passes 10^15), so section 11's large-value examples are replaced by ones the reference accepts (`7^15 / 7^13` is `49`).
- **On the phone** the checks are the task's: "What's seven times eight?", "What's 15 percent of 80?" and "How long is it from 9:15 AM to 4:40 PM?" (one `calculate` call each, then a spoken reply with 56, 12 and 7 hours 25 minutes); the same in airplane mode (`set_network offline`); "What is the capital of Canada?" still calls `knowledge_search`; a calculator error leaves no made-up number in the reply; "A film starts at 7 and runs two hours. When does it end?" is the known miss, recorded and not asserted. All of it on the phone (`validation/calc.sh`) and through the Mac server (`validation/calc-remote.sh`) with the same expectations (airplane mode is the phone's alone).
- **The call cut-off** (section 9) is measured with `tool_decide` for every offer that holds `calculate`: the three always-on tools, and each order of the four with `look`, over the existing phrase files (`knowledge-phrases.json`, whose sums expect `calculate` here; the camera phrases of `tool-phrases.json`), the 20 sums of `calculate-phrases.json`, and "Translate hello into Spanish." (already a `none` phrase of `knowledge-phrases.json`). The camera phrases are rows of the two offers with `look` (expecting `look`); without `look` they are measured as a probe and are not in the rule's table. Measured on V4 on the reset phone (`docs/ai/evidence/CALC/phone-reset.txt`, prompt of one phrase in `calibration-prompt.json`, no `Earlier:` block): three tools 0.73, look last 0.62, look first 0.71; the 20 sums all call `calculate` with the right expression (`arithmetic-passes.json`). The reply setting of `c03-budget.sh` is 31: `calculate`'s definition adds 111 tokens (tool terms of `budget_state`, camera off: 531 before, 642 now). The constant is the rule's value on the committed table (`VolocalTests/Resources/calculate-call-calibration.json`, written by `scripts/calc-calibrate.py`); `CalculateCallThresholdTests` recomputes it.
- **Not built, because the task does not ask for them:** the extra proposals of section 2.2 that the reference does not do.

Approved in general on 2026-12-25. Built on `lane/calc` from main at `108387a0` (version 5 note above). Work tree `../volocal-lanes/calc`, branch `lane/calc`, holding main at `bb7735e2`.

The task text is the source. Section 2 says what stays exactly as the task gives it, what the accepted proposals add, and what limits the build adds. Section 8 lists every choice made where the task is silent.

## Starting point

The build waits until main has both of these:

1. **`knowledge_search`**, through its last item, K05 (`docs/ai/knowledge-search-plan.md` on `lane/ks`).
2. **The post-trained Qwen3.5 2B** as the app's default model.

The calculator itself (sections 2 and 4 to 8) depends on neither. How the tool joins the app does: sections 3 and 9 to 14 are written for main as it will be then.

| On main at the start | What this plan does with it |
|---|---|
| `knowledge_search` is registered after `search_memory` and always offered | `calculate` is registered after `knowledge_search`. The always-on offer becomes `search_memory`, `knowledge_search`, `calculate`. With the camera on, `look` is on offer too: first in a Release build, last in the Debug builds the checks run, where the debug commands register it again (`Volocal/Debug/HarnessCommandsTools.swift:82`) |
| K05's call cut-off for the offer `search_memory` + `knowledge_search`, from a phrase table in which a sum expects no call | the offer changes again, so it gets its own case and its own table, in which a sum expects a `calculate` call (section 9) |
| K05's edits to the pinned tool lists, the pinned tool section and the reply setting of `c03-budget.sh` | the same lines are edited once more (section 10) |
| a `look` result no longer ends the tool rounds; three rounds per message; up to four calls in a step | nothing to build: `calculate` can follow `look` or `knowledge_search` in one turn through the existing loop |
| `validation/k05.sh` | it covers files this work edits, so it runs again before the merge, with `calculate` on offer (section 12) |
| the trained model as the app's default model | every measurement of section 9 is made on it. The two on-device checks expect a `calculate` call, with the same expectations for a remote model (section 12) |

**The trained model and `calculate`.** The model was trained on the `calculate` tool (confirmed by you on 2026-12-25). The task document is what it was trained on for this tool, and section 2.1 keeps all of it: the definition, the return line, the result formats and the error texts. So the checks of section 12 expect a `calculate` call, and section 9 counts a sum as a phrase that should call. The training contract given to the knowledge search session (v2) covers `look` and `knowledge_search` only; its line that a sum gets a reply with no call is written for those two tools.

**The first step of the build** is to merge main into the lane and re-read this plan against it: every `file:line`, the cut-off cases, the pinned lists and the number of covering checks. Lines below are main's at `bb7735e2`. Where K05's plan edits the same line, the text says what K05 leaves there. The re-read includes the tests and the check K05 adds (`VolocalTests/KnowledgeToolTests.swift`, `VolocalTests/KnowledgeCallThresholdTests.swift`, `validation/k05.sh`): any assertion in them that pins the whole offer gets `calculate` added, as the rows of section 10 do. A reference that moved is corrected in this file before any code. A difference that changes what is built is written into this file with its reason, the changed part is reviewed again with the code, and it is in the report.

## 1. What is built

- The calculator: a reader, exact arithmetic and a writer, written for this tool (sections 4 to 7).
- The `calculate` tool around it, registered so it is offered on every turn, local and remote, online and offline (section 3).
- The call cut-off for the new offer, so `search_memory` and `knowledge_search` keep a measured cut-off and `calculate` gets one (section 9).
- The tests of section 11 and the two on-device checks of section 12.
- The edits to existing tests and checks that pin the list of offered tools (section 10).

## 2. What is fixed, what is added, what is limited

### 2.1 Unchanged from the task

1. The tool definition, character for character.
2. The return: one line of JSON, one key (`result` or `error`), a string value, no other fields.
3. Every result format and the five error texts.
4. All 39 rows of the test table.
5. Every expression the task's rules give an answer for returns that answer. The only exceptions are the four limits of section 2.3 and what floating point costs (7.4): a root with no exact value is a floating-point number from then on, as in the task's own row `sqrt(2)`.

### 2.2 Added by the accepted proposals

Proposals 1 to 6 each turn an error the task defines into a result. Proposal 7 settles how the 1,000,000,000,000,000 limit is applied: to the answer, not to a step on the way. Limit 3 of section 2.3 still bounds every step. No result the task defines changes. Each is one rule with its own test rows, and striking one removes nothing else.

"Clock mode" below means: the expression holds at least one clock time.

| # | Added rule | Example | Returns |
|---|---|---|---|
| 1 | length plus or minus length gives a length; below zero is an error | `(12:00 PM - 9:00 AM) + (5:00 PM - 1:00 PM)` | `7 hours` |
| 2 | time plus or minus a length gives a time | `9:00 AM + (5:00 PM - 1:00 PM)` | `1:00 PM` |
| 3 | an hour without minutes, and `a.m.` / `p.m.` with dots | `4 PM - 9 AM`, `4:40 p.m. - 9:15 a.m.` | `7 hours`, `7 hours 25 minutes` |
| 4 | a whole number plus a time or a length, in that order | `45 + 2:30 PM` | `3:15 PM` |
| 5 | hours and minutes written together | `5:10 PM - 2 hours 30 minutes` | `2:40 PM` |
| 6 | outside clock mode, a number with a unit word is a length | `7 hours 25 minutes - 30 minutes` | `6 hours 55 minutes` |
| 7 | only the final answer is held to the 1,000,000,000,000,000 limit | `10^20 / 10^10` | `10,000,000,000` |

These sentences of the task are narrowed:

| Task sentence | Narrowed by | What is still an error |
|---|---|---|
| "Anything else with a time or a length, such as multiplying it, is an error." | 1, 2, 4 | multiplying, dividing, powers, `%`, `sqrt` and a leading minus on a time or a length; time plus time; a number minus a time or a length; a length minus a time |
| "Without a clock time, these words are an error." | 6 | the task's row `3 hours * 2`, because multiplying a length is an error. A bare `3 hours` now returns `3 hours`, and `90 minutes` returns `1 hour 30 minutes` |
| "No implied multiplication" | 5 | everything except the one shape `<number> <hours word> <number> <minutes word>` |
| "Anything it cannot read" | 3 | every other way of writing a time (section 8) |

In clock mode the task's own rule holds as written: a number with a unit word is a number of minutes. So `5:00 PM + 3 hours * 2` is `11:00 PM`.

### 2.3 Limits the build adds

The task says the tool must never crash or hang and must refuse huge powers. The build does that with the four limits below. The figures are mine. No row of the task's table comes near any of them.

**1. The text.** A text of more than 1,000 characters is `could not read the expression`, whatever it holds. The longest row in the task's table is 31 characters.

**2. The size of a negative answer.** The task says "Result of 1,000,000,000,000,000 or more". Read by value, that would write any negative number, however long. The limit is applied to the size of the answer, with or without a minus: `-10^15` is `number too large`.

**3. The size rule.** An exact number keeps at most 1,000 binary digits (about 300 decimal digits) in its numerator and in its denominator. A number that needs more is carried in floating point (a `Double`) from then on.

**4. Odd or even.** A negative number to a power that went through floating point and is 9,007,199,254,740,992 (2^53) or more is `calculator unavailable`. A `Double` that large no longer tells whether the power is odd.

What limits 3 and 4 make visible:

| Input | Returns | True answer |
|---|---|---|
| `2^1001 / 2^1000` | `about 2` | 2 |
| `(10^302 + 1) - 10^302` | `about 0` | 1 |
| `7^400 / 7^399` | `number too large` | 7 |
| `1 / 10^400` | `number too large` | a tiny number |
| `10^-400` | `calculator unavailable` | a tiny number |
| `1 + 0.5^2000` | `calculator unavailable` | 1 |
| `5:00 PM + 10^305` | `could not read the expression` | a time |
| `(-1)^(10^302 + 1)` | `calculator unavailable` | -1 |

In words:

- An answer that went through floating point always carries `about`, whether or not its digits are exact. The task puts `about` only on a rounded value. Floating point cannot tell whether it rounded, so it always says so.
- A step that passes the largest `Double` (about 1.8 × 10^308) is `number too large`, even if the final answer would be small.
- A step that is not zero but is smaller than 2.2 × 10^-308 is `calculator unavailable`.
- A floating-point value is never accepted as a number of minutes, and it counts as a whole power only when the `Double` itself is whole. This holds for every floating-point value, also one that comes from a root and not from a limit: `(-8)^(sqrt(2)^2)` is `no real answer` (true answer 64), because `sqrt(2)^2` is not exactly 2 in floating point.

Inside the size rule everything is exact: `2^600 / 2^599` is `2`, `10^300 / 10^299` is `10`, `5:00 PM + 10^300` is `3:40 AM`.

## 3. The tool as the app sees it

| Property | Value |
|---|---|
| Name | `calculate` |
| Description | the task's text, character for character |
| Arguments | one required string, `expression`, with no description of its own |
| Offered | always (`enabled` is true): every turn, local and remote, online and offline |
| Network, side effects, confirmation, time limit | none (the protocol's defaults) |
| Place in the tool list | directly after `knowledge_search`, in every build |

**The definition, on each path.**

- **Local, as the phone runs it.** The Qwen3.5 model's own chat template writes the tool list (`templateRendersTools`, `Volocal/Tools/Formats/ToolFormatResolver.swift:45`). The app hands it each tool as a JSON object (`ToolPrompt.jinjaTools`, `Volocal/Tools/Formats/ToolPrompt.swift:17`), and the template's `tojson` writes the line.
- **Local, when a template does not write tools.** `Qwen35ToolFormat.systemBlock` writes the line itself through `ToolJSON.dumps`.
- **Remote.** The request's `tools` list holds the same object: same keys in the same order, same strings (`Volocal/LLM/RemoteOpenAIProvider.swift:304`). The request is written without the spaces after `:` and `,`, and the server's template writes the line its model reads.

Both local paths give the task's line byte for byte: same key order, `": "` and `", "` separators, and no `description` key under `expression` because the field has no help text. Section 11 has one test per path.

**The result.** `run` returns the one JSON line as the result text. The existing path carries it unchanged. On the local path it reaches the model between `<tool_response>` and `</tool_response>`. On the remote path it is the tool message (`Volocal/Tools/Formats/OpenAIToolFormat.swift:96`). A `{"error": …}` line also gets the result kind `error` inside the app. That changes three things, none of which the model reads: the word in the log line, the word in the transcript row, and the kind stored with the turn.

**A call that does not fit the definition** (no `expression`, or one that is not a string):

- On the local formats the existing loop answers it with its own text, `invalid arguments: …`, and the tool is not run (`Volocal/Tools/ToolLoop.swift:108`).
- On the remote path such a call does reach the tool, because the remote reader only rejects arguments that are not a JSON object (`OpenAIToolFormat.swift:220-239`). The tool answers `{"error": "could not read the expression"}`.

Neither the loop nor the reader is changed.

## 4. Reading the expression

No `NSExpression`, no JavaScript, no general evaluator. The whole text is read first (sections 4.1 to 4.3). Only a text that reads completely is worked out, so `5 / 0 +` is `could not read the expression`, not a division error.

### 4.1 Characters

1. A text of more than 1,000 characters (Unicode scalars, counted as it arrives) is `could not read the expression`.
2. Every white-space character is removed (Unicode White_Space, which includes the no-break spaces iOS puts before AM and PM). This is the task's "Ignore spaces", taken literally: `1 250` is 1250, `4 : 40 PM` is 4:40 PM, `s q r t ( 9 )` is `sqrt(9)`. Everything below reads the text without spaces.
3. `×` is `*`, `÷` is `/`, `−` (U+2212) and `–` (U+2013) are `-`.
4. "Digit" means `0` to `9`. "Letter" means `a` to `z` and `A` to `Z`. Words and AM/PM markers are compared without regard to case.

### 4.2 Tokens

At each position, exactly one of these applies.

**A. A digit.** Take the longest run `R` of digits and commas.

- **If `:` follows, it is a clock time.** `R` must be one or two digits with no comma. After the `:` come exactly two digits, 00 to 59, and the character after them is not a digit. Then an AM/PM marker may follow. With a marker the hour must be 1 to 12 (12 AM is 0:00, 12 PM is 12:00). Without one the hour must be 0 to 23. Anything else is an error.
- **Otherwise it is a number.** `R` must be all digits, or thousands groups: one to three digits, then one or more groups of a comma and exactly three digits (`1,250`, `12,345,678`). If a `.` follows, at least one digit must follow it, and the longest run of digits is the decimal part. The value is the exact decimal.

**B. A `.` followed by a digit.** A number with no whole part (`.5`). A `.` not followed by a digit is an error.

**After a number** (A or B), one of these may follow directly:

- **An AM/PM marker** (proposal 3). The number must be written as one or two digits, with no comma and no decimal part, and be 1 to 12. The token is the clock time of that hour with minutes 00. A marker after any other number (`13 PM`, `4.5 PM`) is an error.
- **A unit word.** The longest run of letters is exactly one of `hours`, `hour`, `hrs`, `hr` (the number times 60) or `minutes`, `minute`, `mins`, `min` (the number as it is). The token is an **amount** in minutes.
  - After an hours amount, if a second number (rule A or B, not a clock time) follows directly, and a minutes word follows that number directly, the two are one amount: their sum (proposal 5: `2 hours 30 minutes` is 150). If that exact shape does not follow, nothing more is taken.
- Anything else is left for the next token.

**The AM/PM marker** is the four characters `a.m.` or `p.m.`, or a longest run of letters that is exactly `am` or `pm`. So `PMs` is not a marker, and `p.m` without the last dot is not one.

**C. A letter.** The longest run of letters must be `sqrt`, and `(` must follow it directly. The two together are one token, `sqrt(`. Any other word is an error.

**D. One of** `+ - * / ^ % ( )`. Each is a token.

**E. Any other character** is an error.

**After the last token.** If no token is a clock time (the text is not in clock mode), every amount must be a whole number of minutes, or the text is an error (proposal 6): `1.5 hours` is 90 minutes, `1.25 minutes` is an error. This is part of reading, so it comes before any working out.

### 4.3 Order

Tightest first, as the task gives it:

1. brackets and `sqrt( )`
2. `%` after a value: divide by 100
3. `^`, right to left
4. a leading minus
5. `*` and `/`, left to right
6. `+` and `-`, left to right

The reader is in one of two states.

**Waiting for a value.** Accepts a number, a clock time, an amount, `(`, `sqrt(`, or `-` as a leading minus. Anything else is an error, including `+`, `)` and the end of the text.

**Holding a value.** Accepts `%`, a two-sided operator (`+ - * / ^`), `)`, or the end of the text. Anything else is an error. This is what makes `3 (4)`, `(2)(3)`, `10 % 3` and `2 sqrt(4)` errors: there is no implied multiplication.

A `)` with no open bracket, and a bracket left open at the end, are errors. An empty text and a text of spaces only are errors, because the end comes while waiting for a value.

Consequences of the order, each tested: `-2^2` is `-4`; `2^3^2` is `512`; `2^-1` is `0.5`; `2 * -3` is `-6`; `-5%` is `-0.05`; `(1 + 2)%` is `0.03`; `- - 2` is `2`; `2^3%` is 2 to the power 0.03, `about 1.02`.

## 5. Values and operations

Every value is one of three kinds:

- a **number**
- a **clock time**: a minute of the day, 0 to 1439
- a **length**: a whole number of minutes, zero or more

An amount becomes a number in clock mode and a length outside it.

"Whole number" below means an exact whole number, of either sign. A number that went through floating point is never one.

| Left | Operator | Right | Gives |
|---|---|---|---|
| number | `+ - * / ^` | number | number (section 7.4) |
| time | `-` | time | length. If negative, 24 hours are added |
| time | `+` `-` | whole number | time, wrapped past midnight in either direction |
| whole number | `+` | time | the same (proposal 4) |
| time | `+` `-` | length | time, wrapped (proposal 2) |
| length | `+` | time | the same (proposal 2) |
| length | `+` `-` | whole number | length. Below zero is an error |
| whole number | `+` | length | the same (proposal 4) |
| length | `+` `-` | length | length. Below zero is an error (proposal 1) |
| every other pair with a time or a length | | | error |

`%`, `sqrt` and a leading minus take a number. On a time or a length they are errors.

Every error in this section reads `could not read the expression`.

Because a whole number may be negative, `5:00 PM + -30` is `4:30 PM` and `-90 + 2 hours` is `30 minutes`.

**Order of errors.** Reading errors come first (section 4). After that the operations are carried out in the order stage 2 puts them (7.2), and the error is that of the first step that fails. Turning a number that is too long into floating point (section 7.4) is a step, taken when working out reaches that number.

## 6. Writing the result

**Numbers.**

1. Zero is written `0`. A zero that went through floating point is written `about 0`. There is never a `-0`.
2. If the size of the value (without its sign, before any rounding) is 1,000,000,000,000,000 or more, the answer is `number too large`.
3. The number of decimals `d` is 2 when the size is 1 or more. Below 1, `d` is one more than the position of the first decimal that is not zero. So `0.0025` gets 4 decimals and `0.125` gets 2.
4. The value is rounded to `d` decimals, halves away from zero.
5. Trailing zeros and an empty decimal point are dropped. The whole part gets thousands commas. A negative value gets `-` in front.
6. `about ` goes in front when the rounding changed the value, or when the value went through floating point. With a minus: `about -0.13`.

**Lengths.** Hours and minutes, a zero part left out, `0 minutes` for zero: `7 hours 25 minutes`, `1 hour 30 minutes`, `45 minutes`, `2 hours`. The words are `1 hour` and `1 minute` for one, plural otherwise. Hours get thousands commas and are never turned into days. A length of 1,000,000,000,000,000 minutes or more is `number too large`.

**Clock times.** 12 hour, the hour without a leading zero, two digits of minutes: `9:00 PM`, `12:15 AM`, `12:00 PM`.

**The line.** `{"result": "` or `{"error": "`, the text, `"}`. The text never holds a quote, a backslash or a control character, so no escaping is involved. The longest possible line is under 340 characters, well inside the loop's 1,500-character limit for a result.

**Errors.**

| Text | When |
|---|---|
| `cannot divide by zero` | division by zero; zero to a negative power |
| `no real answer` | a negative number to a power that is not a whole number, which includes `sqrt` of a negative number |
| `number too large` | the final answer is 1,000,000,000,000,000 or more in size; a step passes the largest `Double` |
| `could not read the expression` | the text does not read; any breach of the time and length rules |
| `calculator unavailable` | any other failure: a step too small for floating point; a negative number to a floating-point power too large to tell odd from even; a state the code should never reach |

## 7. How the calculator is built

Four new files under `Volocal/Tools/`. The first three depend on nothing else in the app, so every part is tested directly.

| File | Holds |
|---|---|
| `CalculatorBigInt.swift` | whole numbers of any size (7.5) |
| `CalculatorNumber.swift` | a number: an exact fraction or a floating-point value (7.4) |
| `Calculator.swift` | the four stages: tokens (7.1), order (7.2), working out (7.3), writing (7.6) |
| `CalculateTool.swift` | the tool (7.8) |

One entry point:

```swift
enum Calculator {
    enum Failure: Error { case divideByZero, noRealAnswer, tooLarge, unreadable, unavailable }
    /// The JSON line for an expression. Never throws, never traps.
    static func line(for expression: String) -> String
}
```

`line(for:)` runs the four stages in a `do`/`catch`. A `Failure` becomes its text from section 6. Any other error becomes `calculator unavailable`.

### 7.1 Stage 1: tokens

```swift
enum Token {
    case number(Number)          // the exact decimal, in lowest terms
    case time(Int)               // minute of the day, 0...1439
    case amount(Number)          // exact minutes, from a number and a unit word
    case op(Character)           // + - * / ^ %
    case open, sqrtOpen, close
}
static func tokens(_ text: String) throws -> (tokens: [Token], clockMode: Bool)
```

1. Count the Unicode scalars of the text. More than 1,000: `unreadable`.
2. Build an array of scalars without the white space (`Unicode.Scalar.Properties.isWhitespace`), with `× ÷ − –` replaced.
3. One pass over that array with an index, following section 4.2 rule by rule. Every read of the array is behind a bounds test (`i < scalars.count`). Look-ahead (the AM/PM marker, the unit word, the second half of `2 hours 30 minutes`) works on a copy of the index and moves the real index only when the whole shape matched.
4. `clockMode` is true when a `time` token exists. If it is false, every `amount` must have denominator 1, else `unreadable`.

A number's digits are turned into a whole number in groups of nine (multiply by 1,000,000,000, add the group; the first group may be shorter). A decimal part of `k` digits gives the denominator `10^k`. The fraction is then put in lowest terms. An hours amount is the number times 60. A joined amount is the sum of its two parts. Every amount is put in lowest terms.

### 7.2 Stage 2: order

```swift
enum Item {
    case value(Token)                        // number, time or amount
    case negate, percent, sqrt
    case binary(Character)                   // + - * / ^
}
static func postfix(_ tokens: [Token]) throws -> [Item]
```

The shunting-yard method with the two states of section 4.3 and an operator stack held in an array on the heap. There is no recursion anywhere, so brackets nested hundreds deep cost memory and cannot overflow the call stack.

Strengths: `+ -` 1, `* /` 2, leading minus 3, `^` 4.

- **Waiting for a value.** A value goes to the output and the state becomes "holding". `(` and `sqrt(` are pushed. `-` pushes a leading minus and pops nothing.
- **Holding a value.**
  - `%` goes straight to the output, so it binds tighter than everything else.
  - A two-sided operator first pops to the output every operator on top of the stack that is stronger, or equally strong when the incoming one is `+ - * /` (left to right). `^` does not pop an equal `^` (right to left). Popping stops at a bracket. Then the operator is pushed and the state becomes "waiting".
  - `)` pops to the output down to the nearest `(` or `sqrt(`, removes it, and for `sqrt(` adds a `sqrt` item. The state stays "holding". With no open bracket on the stack it is an error.
- **End of text.** The state must be "holding". The stack is popped to the output. A bracket still on it is an error.

### 7.3 Stage 3: working out

```swift
enum Value { case number(Number), time(Int), length(BigUInt) }
static func evaluate(_ items: [Item], clockMode: Bool) throws -> Value
```

A value stack in an array.

- **A value item is pushed.**
  - A number: the size rule of 7.4 is applied, then it is pushed.
  - A time: as it is.
  - An amount: in clock mode it is a number (size rule applied). Outside clock mode it is the length of its numerator. Lengths are not under the size rule. They are bounded by the text: every length stays under 3,400 binary digits.
- **An operator item** pops its one or two operands, applies the table of section 5 with a `switch` over the kinds of the operands, and pushes the result.
- **Pops are guarded.** An empty stack, or anything but exactly one value left at the end, throws `unavailable`. Stage 2 makes this impossible.

**Times.** Wrapping uses the remainder by 1,440 of the whole number or the length, taken on the big whole number. Then `(t + r) % 1440` or `(t + 1440 - r) % 1440` on machine integers, with the sign of a negative whole number turning `+` into `-`. Time minus time is `(a + 1440 - b) % 1440`.

**Lengths.** Adding and subtracting on the big whole numbers. A whole number is applied by its sign: adding a negative whole number subtracts its size, and subtracting one adds its size. A subtraction is first compared: if the result would be below zero, `unreadable`.

### 7.4 Numbers

```swift
enum Number {
    case exact(negative: Bool, numerator: BigUInt, denominator: BigUInt)   // lowest terms, denominator at least 1, zero is +0/1
    case approximate(Double)                                               // zero, or a size from 2.2e-308 to 1.8e308; never -0
}
```

**Exact.** `+ - * /` are the fraction rules on whole numbers, and each result is put in lowest terms with the greatest common divisor. `0.1 + 0.2` is exactly `3/10`. `%` is a division by exactly 100. A leading minus flips the sign of a value that is not zero, exact or approximate, and checks nothing. Zero stays +0.

**Division by zero.** If the divisor is zero, exact or approximate, the error is `divideByZero`. This is tested before dividing.

**The size rule.** A numerator or a denominator of more than 1,000 binary digits turns the value into a `Double` (below), and it is approximate from then on. The rule is applied:

- to every number and clock-mode amount when it is pushed in stage 3
- to the result of every exact `+ - * / %` and every exact power

**Approximate.** An operation with at least one approximate operand turns the other into a `Double` and uses the `Double` operation. Its result is approximate. After each such operation the result `r` is checked:

| `r` | Outcome |
|---|---|
| not a number | `unavailable` (after a power: `noRealAnswer`) |
| infinite | `tooLarge` |
| not zero, and smaller in size than `Double.leastNormalMagnitude` (2.2e-308) | `unavailable` |
| zero, from `* / %` or a power whose operands were both not zero | `unavailable` |
| zero otherwise | a real zero, stored as +0 |

**Exact to `Double`.** For a positive `n/d`:

1. `s = 55 - (bits(n) - bits(d))`. `Q` and the remainder come from dividing `n << s` by `d` when `s` is zero or more, or `n` by `d << -s` otherwise. `Q` has 55 or 56 binary digits.
2. If the remainder is not zero, the lowest bit of `Q` is set.
3. `m = Double(Int(Q))`. This rounds once, to 53 binary digits, to the nearest value with halves to even.
4. `e = m.exponent - s`. If `e` is above 1023: `tooLarge`. If `e` is below -1022: `unavailable`. Otherwise the result is `scalbn(m, -s)`, which is exact.
5. The sign is applied last. Zero converts to 0 before step 1.

Because step 4 refuses every value that is still below the normal range after the rounding of step 3, the conversion never rounds twice.

**`Double` to exact**, used only by the writer. With `m = UInt64(d.significand * 2^52)` (a whole number of 53 binary digits) and `e = d.exponent - 52`: the fraction is `(m << e) / 1` when `e` is zero or more, and `m / (1 << -e)` otherwise. That is the exact value of the `Double`. It is never called for zero: the writer tests zero first (7.6).

**Powers** (`x ^ y`). The rules are tried in this order, and the first that applies decides. "Zero" and "negative" are tested on exact and approximate values alike.

1. **`y` is zero:** 1. Exact if both are exact, otherwise approximate.
2. **`x` is zero:** a negative `y` is `divideByZero`. Otherwise 0, exact if both are exact, otherwise approximate.
3. **`x` is negative and `y` is exact but not whole:** `noRealAnswer`. This is `sqrt(-4)` and `(-8)^(1/3)` alike.
4. **`x` is negative, `y` is approximate and 2^53 or more in size:** `unavailable`. A `Double` that large no longer tells whether `y` is odd.
5. **Both exact and `x` is 1:** 1. **Both exact and `x` is -1** (`y` is whole, by rule 3): 1 for an even `y`, -1 for an odd `y`.
6. **Both exact, `y` whole.** Let `L` be the larger binary length of the numerator and the denominator of `x`. Here `L` is at least 2.
   - If `|y|` has more than 10 binary digits, go to rule 8. This test is made on the big whole number, before `|y|` is turned into a machine integer.
   - Otherwise `k = Int(|y|)`, at most 1,023. If `k × (L - 1) + 1` is above 1,000, the power cannot fit the size rule: go to rule 8.
   - Otherwise the power is computed exactly: numerator and denominator each to the power `k` by repeated squaring, swapped for a negative `y`, with a minus sign when `x` is negative and `y` is odd. The result has at most 2,000 binary digits, and the size rule is then applied to it.
7. **Both exact, `y` is `p/q` in lowest terms with `q` of 2 or more.** Here `x` is positive and not 1.
   - If `q` has more than 10 binary digits, go to rule 8. No exact root exists then, because `q` is larger than the binary length of any exact number.
   - Otherwise the whole `q`-th roots of the numerator and of the denominator are taken (7.5). If both are exact roots, the result is that exact fraction raised to the whole power `p` by rules 5 and 6. If not, or if rule 6 cannot keep that power exact, go to rule 8.
8. **Floating point.** `X` and `Y` are the original `x` and `y` as `Double`, whichever rule sent the power here.
   - If `y` is an exact whole number: `r = pow(|X|, Y)`, with a minus sign when `x` is negative and `y` is odd. Whether `y` is odd is read from the exact `y`.
   - Otherwise `r = pow(X, Y)`.
   - `r` is checked by the table above.

`sqrt(x)` is `x ^ (1/2)`. It is the same code.

This is how huge powers are refused before they are computed. `9^999999999` fails the 10-digit test and costs one `pow` call, which gives infinity, which is `number too large`. `9^99` passes (99 × 3 + 1 = 298), is computed exactly, and fails the limit when written.

**What floating point costs.** An answer that came through floating point is right to about 15 significant digits of the largest number in the calculation. `sqrt(2)^2 - 2` gives a tiny number with `about` (`about 0.00000000000000044` on Apple's maths library), not `0`. No rule is added to hide that.

### 7.5 Whole numbers of any size

```swift
struct BigUInt: Equatable, Comparable {
    private(set) var limbs: [UInt32]     // least significant first, no zero at the top, empty is zero
}
```

Written for this tool. Signs live in `Number`, not here.

**Machine arithmetic.** Limbs are `UInt32`. Every in-between product and sum is made in `UInt64` from operands widened first (`UInt64(a) * UInt64(b) + UInt64(c) + carry` is at most 2^64 - 1). Narrowing back uses `UInt32(truncatingIfNeeded:)`. A shift across limbs treats a bit count of zero as its own case, so no shift by 32 occurs. Every operation strips zero limbs from the top before it returns, so `==` on the limbs is equality of the values.

| Operation | Method |
|---|---|
| from a `UInt64`; to an `Int` | to an `Int` only when the binary length is 62 or less, otherwise `nil` |
| is zero, is one, is odd, binary length, count of trailing zero bits | on the limbs |
| compare, add | limb by limb with carry |
| subtract | limb by limb with borrow. The left side must not be smaller: the operation compares first and throws `unavailable` otherwise |
| multiply | schoolbook, limb by limb |
| multiply by a small number and add a small number | one pass. Used to read decimal digits |
| shift left and right by any count | on the limbs |
| divide by a small number with remainder | one pass from the top limb. The divisor is 1 to 2^32 - 1; zero throws `unavailable`. Used to write decimal digits (divisor 1,000,000,000) and for the remainder by 1,440 |
| divide with remainder | binary long division: the dividend's bits are brought down one at a time from the top into a remainder that starts at zero; when the remainder is not smaller than the divisor, the divisor is subtracted and the quotient bit is set. A zero divisor throws `unavailable` |
| greatest common divisor | the binary method: shifts and subtractions only. With a zero operand the result is the other operand |
| power by a machine integer | repeated squaring |
| whole `q`-th root, `q` a machine integer of 2 or more | For `n` = 0 the root is 0. With `b` the binary length of `n`: if `q` is `b` or more, the root is 1. Otherwise the root is built from bit `ceil(b / q) - 1` down to bit 0: a bit stays set if the candidate to the power `q` is not above `n`. The power stops early once it has more binary digits than `n`. The root is exact when root to the power `q` equals `n` |
| to decimal digits | repeated division by 1,000,000,000; every group but the first is padded to nine digits |

### 7.6 Stage 4: writing

```swift
static func write(_ value: Value) throws -> String
```

Section 6, in whole numbers. For a number, `negative` is its sign and `approximate` is whether it went through floating point.

1. If the value is zero: the text is `0`, or `about 0` when approximate. Nothing below runs. Otherwise `p/q` is the size of the value as a fraction. An approximate value is turned into its exact fraction here (7.4), after the zero test.
2. If `p ≥ 10^15 × q`: `tooLarge`.
3. If `p ≥ q`, `d` is 2. Otherwise find the smallest `j` of 1 or more with `p × 10^j ≥ q`, and `d` is `j + 1`. The search ends, because `p` is not zero: `j` is at most 308.
4. `n = (2 × p × 10^d + q) / (2 × q)`, rounded down. That is the size times `10^d`, rounded with halves away from zero.
5. The rounding was exact when `n × q` equals `p × 10^d`.
6. `n` is written in decimal, with zeros added on the left up to `d + 1` digits. The point goes `d` digits from the right. Trailing zeros after the point are dropped, and the point with them if nothing is left. The whole part gets commas.
7. `-` in front when negative. `about ` in front of that when the rounding was not exact or the value is approximate.

A length `m`: if `m ≥ 10^15`, `tooLarge`. Otherwise `m / 60` hours and `m % 60` minutes on machine integers, written as section 6 says.

A time `t`: `h = t / 60`. The hour shown is 12 when `h % 12` is zero, otherwise `h % 12`. `AM` when `h` is below 12, otherwise `PM`.

### 7.7 Never crash, never hang

- No forced unwrap, no `try!`, no `fatalError`, no unchecked array index.
- No arithmetic on machine integers that can overflow. A big whole number becomes a machine integer only after a test has shown it is small (rules 6 and 7, the length writer). Every count is a binary length or a position in the text.
- No recursion. Both stacks are arrays.
- Every loop is bounded by the 1,000 characters of the text or by the size of the numbers. Stored exact numbers have at most 1,000 binary digits. Sums, products and powers before the size rule is applied, the trial powers of a root and the writer's product have at most 2,010. A number as written, a length, and the shifted dividend of a conversion have at most 3,400.
- No time limit and no waiting.
- `run` does not run on the main thread: the loop starts each call in its own task (`Volocal/Tools/ToolLoop.swift:114`).

**Measured cost.** A trial build of 7.5 in Swift, run on the Mac with the heaviest 1,000-character inputs (chains of `7^333` powers and roots, long sums of fractions), took at most 56 ms with optimisation and about 2.5 s without. The phone's debug build is not optimised. Those inputs are in the suite (section 11). The suite asserts that each returns a line; it asserts no time.

### 7.8 The tool

`Volocal/Tools/CalculateTool.swift`, built like `MemoryTool`:

```swift
final class CalculateTool: Tool {
    let name = "calculate"
    let description = "Work out a sum exactly. Call it for any arithmetic, however easy, including percentages, splitting an amount, and time between clock times. Write the expression with digits and + - * / ^ % ( ) sqrt(). Clock times look like 4:40 PM - 9:15 AM."
    let schema = ToolSchema(fields: [ToolField(name: "expression", kind: .string)])
    @MainActor var enabled: Bool { true }

    func run(_ call: ToolCall, context: ToolContext) async -> ToolResult {
        var line = #"{"error": "could not read the expression"}"#
        if case .string(let expression)? = call.arg("expression") { line = Calculator.line(for: expression) }
        return ToolResult(callID: call.id, name: call.name, kind: line.hasPrefix(#"{"result""#) ? .ok : .error, text: line)
    }
}
```

Every other property keeps the protocol's default. Registration is one line, `toolRegistry.register(CalculateTool())`, directly after the line that registers `knowledge_search`. K05 adds that line after `toolRegistry.register(memoryTool)` (`Volocal/Pipeline/VoicePipeline.swift:151`).

**One debug command**, `calculate_run {expression}`, added to `Volocal/Debug/HarnessCommandsTools.swift` on the model of `memory_tool_run` (`Volocal/Debug/HarnessCommandsSearch.swift:65-83`). It builds a `calculate` call and runs it through the app's real tool loop on the phone, and returns the result's kind and text. The on-device check uses it (section 12).

## 8. Where the task is silent

Each row is a choice I made. Each is tested.

| Input | Returns | Why |
|---|---|---|
| `2^-1` | `0.5` | a minus at the start of an exponent is a leading minus |
| `2^0.5` | `about 1.41` | `^` is supported and the task does not limit the exponent |
| `27^(1/3)`, `0.25^0.5` | `3`, `0.5` | exact roots stay exact |
| `(-8)^0.5`, `(-8)^(1/3)` | `no real answer` | the same case as `sqrt` of a negative number: a negative number to a power that is not whole |
| `0^0` | `1` | the usual convention |
| `0^-1` | `cannot divide by zero` | it is one over zero |
| `-10^15` | `number too large` | limit 2 of section 2.3 |
| `999999999999999.999` | `about 1,000,000,000,000,000` | the value is below the limit, so it is written, and it rounds to this |
| `100 - 20%` | `99.8` | the task's rule: `%` only divides by 100 |
| `5%%` | `0.0005` | `%` applied twice |
| `+5` | error | the task lists a leading minus only |
| `3,5`, `1,25`, `1,2345` | error | a comma is read only as a thousands separator |
| `0,500` | `500` | it has the shape of a thousands group |
| `1 250`, `2 3` | `1,250`, `23` | "Ignore spaces" |
| `5.` | error | a decimal point needs digits after it |
| `.5` | `0.5` | |
| `007` | `7` | |
| `１２` (full-width digits) | error | digits are `0` to `9` |
| `4:40:30`, `24:00`, `13:00 PM`, `0:30 AM`, `4:60`, `4:5 PM`, `004:40` | error | not a time as the task writes one |
| `04:40 PM`, `09:15`, `04 PM` | accepted | a leading zero on the hour |
| `4 : 40 P M - 9:15 AM` | `7 hours 25 minutes` | "Ignore spaces" |
| `4:40 P.M. - 9:15 A.M.` | `7 hours 25 minutes` | case is ignored |
| `4 p.m` (no last dot), `13 PM`, `4.5 PM`, `noon` | error | |
| `7:00 PM + 1.5`, `0.5 + 2:30 PM`, `(5:00 PM - 9:00 AM) - 30.5` | error | the task says a whole number, and a number of minutes |
| `7:00 PM + sqrt(2)` | error | minutes must be an exact whole number |
| `5:00 PM + -30` | `4:30 PM` | a whole number may be negative |
| `2:30 PM - 3 * 24 * 60` | `2:30 PM` | wraps over whole days |
| `(5:00 PM - 4:00 PM) - 90` | error | a length below zero has no written form |
| `(9:01 AM - 9:00 AM)` | `1 minute` | singular, as the task writes `1 hour` |
| `(5:00 PM - 9:00 AM) + 60000` | `1,008 hours` | commas as for numbers; never days |
| `3HOURS`, `SQRT(9)`, `4:40 pm` | accepted | case is ignored for words, as it is for AM and PM |
| `5:00 PM - 2 hours 90 minutes` | `1:30 PM` | the two parts are added as written |
| `2 hours 90 minutes` | `3 hours 30 minutes` | the same, outside clock mode |
| `5:00 PM + 1 hour 1,000 minutes` | `10:40 AM` | the second number is read by the same number rules |
| `1 hour and 30 minutes`, `30 minutes 1 hour`, `(1 + 2) hours`, `16:40 hours`, `3 h` | error | a unit word follows a number, and only hours-then-minutes join |
| `30 minutes - 1 hour` | error | a length below zero |
| `90 minutes`, `1.5 hours` | `1 hour 30 minutes` | proposal 6: a length is written as a length |
| `3 hours + 30` | `3 hours 30 minutes` | a length plus a whole number of minutes, the task's own rule |
| `1/0 + 1.25 minutes` | `could not read the expression` | reading errors come first |
| `7 x 8`, `2**3`, `√9`, `1e5`, `15% of 84`, `$12.50`, `12 =` | error | not in the task's list. The model gets the error back and can call again in the same turn |
| `sqrt(2) - sqrt(2)` | `about 0` | a zero that went through floating point |
| `1 / (sqrt(2) - sqrt(2))` | `cannot divide by zero` | a floating-point zero is a zero |
| `0.5^1000` | `about 0.000…0093` (303 decimals) | the 2 significant digits rule as written. The task has no text for "too small" |
| `0.5^2000` | `calculator unavailable` | too small for floating point |
| `10^400` | `number too large` | a step passed the largest `Double` |
| a text of 1,001 characters | error | limit 1 of section 2.3 |

## 9. The call cut-off

**What breaks without this.** Before the model writes, the app reads how likely its first token is the start of a tool call. At or above a cut-off the model may call. The cut-off belongs to the exact list of tools on offer (`Volocal/Tools/NativeToolCalling.swift:46-52`): 0.35 in general, a measured value for `search_memory` alone, and after K05 a measured value for `search_memory` + `knowledge_search`. Once `calculate` is always on offer the list is a new one. Every turn then falls back to 0.35, a value nobody measured for these tools on this model.

**The fix.** One more case in the same function, with its own measured constant:

```swift
case ["search_memory", "knowledge_search", "calculate"]: calculateOfferThreshold
```

The cases main has at the start stay as they are, with their constants, tables and tests. With `calculate` always on offer, the app itself no longer reaches the two older measured cases. They are then reached only by the tests and debug commands that name their own tools.

**The offer with the camera on** holds four tools. `look` is first in a Release build and last in a Debug build (see "Starting point"), and the function matches the list in order, so both orders are handled. Version 3 of this plan left the offers with `look` at 0.35 because main did. K05 gives its own offer with `look` a rule, and this work follows it. Each order keeps 0.35 on one condition, checked on the same phrases with the four tools on offer in that order: at 0.35, the share of the phrases that should call and do is at least that share on the three-tool offer at its fitted value. Where it is lower, that order gets its own case and constant by the same rule, the same test recomputes it, and `validation/v04.sh` must pass with it. A turn on the phone always has the Debug order, so `v04.sh` proves that order. The Release order is covered by the measurement, the table and the test.

**The phrases.**

- K05's 90 (`VolocalTests/Resources/knowledge-phrases.json`: core 12, calibration 42, held-out 36). Each expects `knowledge`, `memory` or `none`. Its sums expect `none`, because that table is for an offer without a calculator. In this work's table a row of it expects `calculate` when its answer is worked out from numbers the phrase itself gives: a sum, a percentage, a split, a time between clock times. A row that asks for a fact which happens to be a number stays as K05 has it. The table lists the rows this picks. K05's file is not changed.
- 20 arithmetic questions of this work, each with its exact answer, in the kinds the description names: plain sums, percentages, splitting an amount, time between clock times (`VolocalTests/Resources/calculate-phrases.json`). 12 are calibration and 8 are held out, the proportion of K05's set. "What's 15 percent of 84?", the question the two checks of section 12 ask, is one of the 8, so it has no part in choosing the constant.
- The memory question that `validation/t04.sh` and `t04-remote.sh` ask and the spoken fact question that `validation/k05.sh` asks, so risk 2 of section 14 is known for them at this point.

**How it is measured.** On the iPhone, with a lane build that has the tool registered and the trained model loaded, using the existing debug command `tool_decide`. It returns the call probability for each phrase without running a turn: once with the three always-on tools on offer, and once for each of the two orders with `look`.

For each arithmetic question, and for the `t04` question and the `k05` fact question, one local pass (`tool_pass`, with the app's own offer) also records which tool the model calls and the arguments it writes. A recorded expression, decoded from the JSON text the pass returns, is then given to `calculate_run` (7.8), which returns the tool's line for it. So the table holds, for each arithmetic question, the expression the trained model writes and the line the calculator returns for it. An expression that comes back `could not read the expression` is reported to you with its text. The reading rules are the task's and the accepted proposals'; this step adds none.

The remote path has no cut-off: the model that answers decides. Nothing is measured for it, and the remote check has the same expectations as the local one (section 12).

The camera is off for the passes, so the app's own offer is the three always-on tools. These passes take the model's most likely output. A real turn on the local model samples, so they say what to expect of the checks' real turns and do not stand in for them.

This is a measurement made while building, with the device lock. It records no check as passed. It comes before the review because it produces a constant, and the constant is code the review must see.

**How the constant is chosen.** By K05's rule, which is the memory work's: on the core and calibration phrases, the value with the largest gap between the share of the `knowledge`, `memory` and `calculate` phrases that call and the share of the `none` phrases that call. Ties go to the higher value. The held-out phrases are never used to choose.

The arithmetic rows expect a call: the model was trained on this tool, and the tool's description says "Call it for any arithmetic, however easy".

The constant is never set by hand. Any value it takes comes from the rule on the committed table, and a test recomputes it.

The table and the constant are committed as `VolocalTests/Resources/calculate-call-calibration.json`, with the model's name.

## 10. Existing files edited

Where K05's plan edits the same line, "K05 leaves" says what this work finds there.

| File and line | Edit | Why |
|---|---|---|
| `Volocal/Pipeline/VoicePipeline.swift`, after the line K05 adds below `:151` | one line: register the tool | registration |
| `Volocal/Tools/NativeToolCalling.swift:40-53` | the case and the constant of section 9, and a four-tool case for each order where its condition fails; the comment on which offer is the app's normal one, as K05 leaves it | registration changes the offer |
| `Volocal/Debug/HarnessCommandsTools.swift` | the `calculate_run` command | the on-device check runs the tool through the real loop |
| `Volocal.xcodeproj/project.pbxproj` | regenerated by `xcodegen generate` | new files |
| `VolocalTests/ToolLoopTests.swift:407` | K05 leaves `search_memory`, `knowledge_search`, `echo`. `calculate` goes in after `knowledge_search`. Test 11 of section 11 is added to this file | pins the offer; the test needs this file's private helpers |
| `validation/t04.sh:134`, `validation/t04-remote.sh:116` | K05 leaves `["search_memory", "knowledge_search"]`. It becomes `["search_memory", "knowledge_search", "calculate"]`, and the sentence printed with it names the three tools | pins the offer |
| `validation/t04.sh:176-195`, the false-call step | K05 leaves it taking its phrase from K05's table at the cut-off of the offer the turn has (`:179-184`). The turn's offer is now the three tools, so those lines read this work's table and constant in the same way, and take a phrase that expects `none`. The comment (`:176-178`) names that table and offer. The recorded line (`:193-195`) names every tool called. The two assertions and their printed sentences are not touched | the step must use the table of the offer its turn has; a record that looks for one tool's name would write a `calculate` call down as no call |
| `validation/c03-budget.sh:169`, and the comments that name the tools on offer | K05 leaves `["search_memory", "knowledge_search"]`. It becomes the three tools | pins the offer |
| `validation/c03-budget.sh:186-195` and its `# covers:` line | the phone's tool section is compared with a new pinned file, `VolocalTests/Resources/calculate-tool-section.txt` | the section now holds three tools |
| `validation/c03-budget.sh:149` | the reply setting of the 1,024-token case is lowered again | see below |
| K05's `VolocalTests/KnowledgeToolTests.swift`, `VolocalTests/KnowledgeCallThresholdTests.swift` and `validation/k05.sh` | any line that pins the whole offer gets `calculate` added. The lines are found by the re-read at the start | pins the offer |
| `docs/ai/initial-spec.md` section 4I and `:230`; `docs/ai/context-plan.md:935` | one paragraph on the tool; the sentences on the call cut-off per offer, as K05 leaves them, also name the new offer and its constant | the spec is kept current |

The rest of `t04.sh`, `t04-remote.sh` and `k05.sh` stays as written and runs again:

- `t04.sh:138` and `t04-remote.sh:122` ("every call the model made is `search_memory`", for a memory question) now also test that the model does not pick `calculate`.
- `k05.sh`'s spoken turns (a fact question answered through `knowledge_search`; `look`, then `knowledge_search`) now run with `calculate` on offer.
- The false-call step of `t04.sh` needs a `none` phrase that reaches the cut-off. Without one it fails (`:187`), as it does at `bb7735e2`. K05 meets that case first, on the same model with its own table, and its approved plan does not say what the step does then. If the step on main at the start handles it, this work keeps that with its own table. If it does not and this work's table has no such phrase, the step fails and the merge is blocked (risk 4 of section 14).

**The one place a check's setup changes.** `c03-budget.sh` proves that the fitter drops turns when the window is small. Its case sets the window to 1,024 tokens and reserves room for the reply. At `bb7735e2` that is 250 tokens, which leaves earlier turns 104 (recorded: `n 1024, sys 210, tools 423, R 250, T 37: H 104`). K05 lowers the reply setting by the token count of the `knowledge_search` definition, so the turns keep that room. This work lowers it again by the token count of the `calculate` definition, counted with the model's tokenizer. The section recorded there is 1,719 characters for 423 tokens. At that rate the two definitions (463 and 427 characters) are about 220 tokens, which leaves the setting near 30. It accepts 1 to 2,048, and the case reads its prompt at the first token of the reply, so a small reply setting cuts nothing the case looks at. What the case asserts (`0 < turns in the prompt < turns the window kept`) is not touched.

The new pinned section file is K05's pinned section (`VolocalTests/Resources/knowledge-tool-section.txt`) with the task's definition line added after the `knowledge_search` line. A test asserts that relation and that the app renders exactly that file. K05's file and the memory tool's file stay, with their tests.

## 11. Tests

None needs a model, audio or hardware. Pinned files are read from the test bundle, so the suites pass in the Simulator and on the iPhone. The two suites are not tagged for the Simulator, so they run on the iPhone in the lane, on the reviewed code, before the merge. A suite that has its iPhone pass is not run again at the gate on main unless its code changed in between.

**`CalculateToolTests`**

1. The 39 rows of the task's table and addition, through the tool's `run`, each compared with the exact return line.
2. Every example of sections 2.2, 2.3, 4.1 and 4.2, every row of section 8, and the consequences listed in 4.3 and 5.
3. Large values that stay exact: `7^40 / 7^38` is `49`; `(2^200 + 1) - 2^200` is `1`; `123456789^3 / 123456789^2` is `123,456,789`; `2^600 / 2^599` is `2`; `10^300 / 10^299` is `10`; `1.05^10` is `about 1.63`; `(-1)^(3^600)` is `-1`.
4. Floating point: `1.005^360` is `about 6.02`; `1000 * 1.005^360` is `about 6,022.58`; `sqrt(2) * sqrt(2)` is `about 2`. Expected texts for floating-point rows are worked out independently (Python's `fractions` and `decimal`), not copied from a run of the code. Only rows whose text cannot depend on the last digit of a `Double` are pinned.
5. The parts on their own: `BigUInt` operations against known values at limb boundaries (2^32, 2^64) and at 1,000 and 2,000 binary digits; exact to `Double` on halfway cases and at both ends of the range; the writer on every `x.xx5` boundary, on 0.0995, 0.995 and around 10^15.
6. The definition, one test per path of section 3: `Qwen35ToolFormat.systemBlock` writes the task's line; the object handed to the template, written by the template library's `tojson`, is the task's line; the remote request's `tools` entry has the same keys, order and strings.
7. The tool section with the three always-on tools equals the pinned file, and the pinned file equals K05's pinned section with the task's line added after the `knowledge_search` line.
8. A call that does not fit: `run` with no argument and with a whole-number argument returns `{"error": "could not read the expression"}`; the remote reader turns `{}` into a call that reaches the tool.
9. Never crashes, always an error: empty text; spaces only; 100,000 characters; 20,000 random strings from a fixed seed with no digit in them (letters, symbols, other scripts). Every one returns an error line with a text from the task's table.
10. Never crashes, any outcome: 499 nested brackets; a 1,000-digit number; the heaviest inputs of 7.7; 20,000 random strings from a fixed seed built from the tool's own characters and words. Every one returns one line of JSON with exactly one key, `result` or `error`, and an error is one of the five texts.
11. Through the app: a pipeline with a scripted model that writes one `calculate` call. The result message handed to the next pass is `{"result": "12.6"}`, and the reply is spoken. It runs in the Simulator in the lane and on the iPhone at the gate. This test goes into `VolocalTests/ToolLoopTests.swift`, because the scripted model and the pipeline helper it needs are private to that file.

**`CalculateCallThresholdTests`**

12. The constant equals the value the committed table gives by the rule of section 9, with the counts of calling phrases on each set. For each order of the offer with `look`, the condition holds on the table, or that order's own constant equals the value the rule gives.
13. The offer `search_memory` + `knowledge_search` + `calculate` uses the new constant. Every other offer gives what it gives on main at the start: the same tools in another order, the two older measured offers, and the offers with `look` (unless section 9 gives an order of the four-tool offer its own constant).

## 12. On the iPhone

Two new checks, built like `t04.sh` and `t04-remote.sh`. Both carry `# covers:` lines for the new files and `# serial-audio`. The phone runs the app's default model, the trained one. The remote check has the same expectations as the local one: the only difference is how the model is called. The camera is off in both, so the offer is the three always-on tools. Replies are capped at 160 tokens as in those two checks, and the remote check takes sampling out as `t04-remote.sh` does. Every setting is read first and put back on exit.

**`validation/calc.sh`** (local model)

1. The tools on offer are exactly `search_memory`, `knowledge_search` and `calculate`, with the app's network on and with it off.
2. `calculate_run` on the phone, through the app's tool loop: `15% * 84` returns `{"result": "12.6"}` with kind `ok`; `4:40 PM - 9:15 AM` returns `{"result": "7 hours 25 minutes"}`; `100 / 3` returns `{"result": "about 33.33"}`; `5 / 0` returns `{"error": "cannot divide by zero"}` with kind `error`.
3. With the network off, one local pass with the app's own offer (`tool_pass`). Its prompt holds the task's definition line byte for byte, directly after the `knowledge_search` line.
4. With the network off, one real turn: "What's 15 percent of 84?". The model decides for itself and nothing is forced. Asserted:
   - the model calls `calculate`, and no other tool
   - the tool's result is `{"result": "12.6"}`, whichever expression the model wrote for it
   - the newest prompt after the turn (`last_prompt`) holds that line between `<tool_response>` and `</tool_response>`
   - the turn ends with a spoken reply, and the reply holds `12.6`

   The expression the model wrote is recorded.

**`validation/calc-remote.sh`** (a remote model answers)

1. The same offer.
2. One remote pass (`remote_pass`), then the request it sent, read with `last_remote_body`. The request's `tools` list holds the definition: same keys, order and strings.
3. One real turn with the same question, answered by the remote model. Asserted: the same four things, with the result line read as the content of a tool message in the newest request after the turn (`last_remote_body`).

The question and its expected result are fixed here, before anything is measured. Neither is changed afterwards to make a step pass. The cut-off is never set by hand to make the model call: it comes from the rule of section 9.

**The batch before the merge.**

- `VoicePipeline.swift` and `NativeToolCalling.swift` are covered by 19 existing on-device checks at `bb7735e2`, and K05 adds at least `k05.sh`. The number is counted again at the start. All of them run again, plus the two new ones. That is also right on the merits: every prompt the model reads now holds one more tool.
- All of them use the model and the speaker, so they run one at a time. The runner ends each at 10 minutes. The two with a recorded time took 7.5 and 8.7 minutes. So the batch is three and a half hours of phone time or more.
- The new files under the test resources make every existing test suite run once more, on the iPhone and in the Simulator, then, at the gate on main, each one that has no iPhone pass yet. Each run of the test runner has its own 15-minute limit, and a run over it is a failure.
- **This cannot fit the 30-minute limit for validating a change.** Registering an always-offered tool edits a file that all these checks cover, and that cannot be avoided. The plan keeps the merge rule (every covering check passes on the iPhone before the merge) and gives the batch to a separate agent. The checks this work edits or adds, and `k05.sh`, run first, in one call of the runner that names them. The runner takes them in name order: `c03-budget`, `calc`, `calc-remote`, `k05`, `t04`, `t04-remote`.
- A failure in any of them blocks this merge until it is fixed in the app.

## 13. Order of work

1. Merge main into the lane and re-read this plan against it ("Starting point"). Start the 30-minute merge watchdog. Commit the tool file (7.8) and the `Calculator.line(for:)` entry point, so both parts below compile.
2. Two agents at once, on different files:
   - (a) the calculator (7.1 to 7.6) and `CalculateToolTests` items 1 to 5, 9 and 10, in the Simulator
   - (b) registration, the debug command, the pinned lists, the pinned section file, tests 6 to 8 and 11, and the two device scripts
3. With both in the lane: the measurement of section 9 on the phone, with the trained model. Then the constant, its table and its tests, and the growth of the tool section for `c03-budget.sh`.
4. Adversarial review, scope first: every behaviour traced to a line of the task, an accepted proposal, a limit of 2.3 or a row of section 8. Fix, review again until it passes, then `scripts/review.sh pass`.
5. Tests and the iPhone checks, once, on the reviewed code: every suite, then the batch of section 12.
6. `scripts/lane.sh integrate calc`, the gate on main, deploy main's build to the phone.
7. Report: branch, commit, every file changed (new files, and each edit of section 10), each row of "Done when", and the measured figures of section 9 with the expressions the model wrote.

## 14. Open risks

The local side of each is known after step 3, before the review and before any check runs. Two things are first known when the checks run, in the first group of the batch: what a remote model does, and the step of `k05.sh` that starts with a picture.

1. **The model and `calculate`.** The two checks assert that the model that answers, local or remote, calls `calculate` for "What's 15 percent of 84?" and writes an expression the calculator reads. If it does not call (locally, at the measured cut-off), writes something the reading rules reject, or replies without the result, the checks fail and the merge is blocked. The app decides only the cut-off, and that comes from the rule on the table. The prompt is frozen and the reading rules are the task's. The report says so, with the table.
2. **The other tools with one more on offer.** `t04.sh` and `t04-remote.sh` need their memory question answered with `search_memory`. `k05.sh` needs its fact question answered with `knowledge_search`, and `look` followed by `knowledge_search`. Locally each question must first reach the new cut-off.
   - If a question does not reach the cut-off, its check fails and the merge is blocked until the app's call decision is fixed. What that change is cannot be said before the table exists. It is designed from the table, in this lane, and reviewed with the rest. It is not a constant set by hand, a change to the check or a change to the prompt.
   - If the model picks `calculate` for one of those questions, that is the model's own choice of tool. The check fails and the merge is blocked. The report says so, with the measured figures.
3. **`r02.sh` holds the local take-over after a remote stall to 2,500 ms.** Every prompt is about 100 tokens longer. If it fails, that is fixed in the app before the merge.
4. **The false-call step of `t04.sh` may find no phrase.** It needs a phrase that expects no call and still reaches the cut-off. If this work's table has none and the step on main does not handle that, the step fails and the merge is blocked. The report says so, with the table.

No check is loosened and no prompt wording is changed for any of these.

## 15. Done when, mapped

| Task | Proven by |
|---|---|
| 1. Every row passes as an automated test | section 11, test 1 |
| 2. Empty, very long and random text returns an error without crashing | section 11, tests 9 and 10 |
| 3. The app's existing tests still pass | step 5 of section 13: every suite runs, with the pinned lists of section 10 updated |
| 4. Branch, commit and files reported | step 7 of section 13 |
