# calculate: spec and plan

For review. Nothing is built yet. Work tree `../volocal-lanes/calc`, branch `lane/calc`, cut from main at `69a15052`.

The task text is the source for everything here. Where the task is silent and the code still has to do something, the choice is listed in section 7 so it can be changed before any code exists.

## 1. Scope

Built: the `calculate` tool, its registration, its tests, and the on-device check the repo requires for every feature.

Not changed: the prompt builder, persona, mood handling, tool-call parsing, the tool loop, history, `look`, `knowledge_search`, generation settings, voice and remote LLM code.

Section 9 lists what registration runs into outside this scope. Those are reported, not fixed.

## 2. The tool as the app sees it

| Property | Value |
|---|---|
| Name | `calculate` |
| Description | the task's text, character for character, in one place (`CalculateToolText.description`) |
| Arguments | one required string, `expression`, with no description of its own |
| Offered | always: every turn, local and remote, online and offline |
| Network | none |
| Side effects, confirmation | none |
| Time limit | none declared (it cannot run long, section 6) |
| Ends the tool rounds | no. After a result the existing loop lets the model call again or speak, as it does for `search_memory` |
| Order in the tool list | after `search_memory` (registration order) |

The existing renderer already writes a tool with these fields as exactly the task's JSON line: same key order, `": "` and `", "` separators, and no `description` key under `expression` because the field has no help text (`Volocal/Tools/Formats/ToolJSON.swift:316-358`). A test pins the rendered line against the task's line byte for byte.

The result goes back through the existing path unchanged. The tool sets the result text to one line, `{"result": "56"}` or `{"error": "cannot divide by zero"}`, and the Qwen3.5 format wraps it in `<tool_response>` as it does for every tool. A failure is also marked as an error inside the app, so the transcript line and the log show it as one. The model sees only the JSON line.

## 3. Reading the expression

A reader written for this tool. No `NSExpression`, no JavaScript, no general evaluator.

Two steps. The whole text is read first. Only a text that reads completely is worked out, so `5 / 0 +` is `could not read the expression`, not a division error.

Before reading:

- Spaces of any kind between tokens are dropped, including the narrow no-break space iOS puts before AM and PM.
- `×` is `*`, `÷` is `/`, `−` and `–` are `-`.

Tokens:

- A number: digits, optionally a decimal part (`12`, `12.5`, `.5`). Thousands commas are removed when they sit in groups of three (`1,250`, `12,345,678.5`).
- A clock time: `H:MM` followed by AM or PM in any case, with or without a space, hour 1 to 12. Or `H:MM` alone, hour 0 to 23, read as 24 hour. Minutes are two digits, 00 to 59.
- `+ - * / ^ % ( )` and `sqrt(`.
- A unit word right after a number: `hours`, `hour`, `hrs`, `hr`, `minutes`, `minute`, `mins`, `min`.

Order, tightest first, as the task gives it:

1. brackets and `sqrt( )`
2. `%` after a value: divide by 100
3. `^`, right to left
4. a leading minus
5. `*` and `/`, left to right
6. `+` and `-`, left to right

Two values side by side with nothing between them are an error (`3 (4)`, `10 % 3`, `2 3`).

## 4. Numbers, times and lengths

Every value is one of three kinds: a number, a clock time, or a length of time.

**Numbers** are exact fractions of whole numbers of any size, so `0.1 + 0.2` is `0.3` and `2 / 3 * 3` is `2`. Only two operations leave exact maths: a square root that is not exact, and a power with a fractional exponent. Those go through floating point, and the result is then carried on as the exact value of that floating-point number.

**Clock times** follow the task:

| Left | Operator | Right | Gives |
|---|---|---|---|
| time | `-` | time | a length. If negative, 24 hours are added |
| time | `+` or `-` | a whole number (minutes) | a time, wrapped past midnight |
| length | `+` or `-` | a whole number (minutes) | a length |
| anything else with a time or a length | | | `could not read the expression` |

**Unit words** count only when the expression holds a clock time somewhere. A word turns the number in front of it into minutes: hours times 60, minutes as they are. After that the normal order applies, so `7:00 PM + 1 hour + 30 minutes` is `8:30 PM`. The minutes added to a time or a length must come out whole: `1.5 hours` is 90 and is accepted, `1.5` on its own is not. Without a clock time in the expression a unit word is an error.

## 5. Writing the result

- **Numbers:** rounded to 2 decimals, halves away from zero. Below 1 in size, as many decimals as it takes to show 2 significant digits (`1 / 400` is `0.0025`). Trailing zeros dropped, commas in the thousands, no currency or units. `about ` in front when the written value is not the exact value.
- **Lengths:** `7 hours 25 minutes`, `1 hour 30 minutes`, `45 minutes`, `2 hours`, `0 minutes`. A zero part is left out. Hours are not turned into days.
- **Clock times:** 12 hour, `9:00 PM`, `12:15 AM`.

Errors use the task's wording and nothing else:

| Case | Text |
|---|---|
| Division by zero | `cannot divide by zero` |
| Root of a negative number | `no real answer` |
| 1,000,000,000,000,000 or more | `number too large` |
| Anything it cannot read, and every breach of the time rules | `could not read the expression` |
| Any other failure | `calculator unavailable` |

## 6. Never crash, never hang

- The reader and the evaluator keep their own stacks on the heap. Brackets nested a thousand deep cost memory, not call stack, so deep nesting cannot overflow the stack of the thread a tool runs on.
- No arithmetic on fixed-size integers that can overflow. No forced unwraps and no unchecked indexing.
- A power is sized before it is computed, from the size of the base and the exponent. If the result would be 10^15 or more, the answer is `number too large` and nothing is computed.
- A power with a whole exponent is exact while its numerator and denominator stay within 1,000 digits. A longer one goes through floating point instead.
- An expression longer than 1,000 characters is `could not read the expression`. With that bound, the worst case is a few milliseconds of work.
- No time limit and no waiting anywhere.

The two figures of 1,000 are mine. The task asks that very long text returns an error and that huge powers are refused before computing, and gives no figure. The longest row in the task's table is 31 characters.

## 7. Where the task is silent

Each row is a choice I made. Any of them can be changed now at no cost.

| Input | Returns | Why |
|---|---|---|
| `2^-1` | `0.5` | a minus at the start of an exponent is a leading minus |
| `2^0.5` | `about 1.41` | `^` is supported and the task does not limit the exponent |
| `(-8)^0.5` | `no real answer` | same case as the root of a negative number |
| `0^0` | `1` | the usual convention |
| `+5` | could not read | the task lists a leading minus only |
| `3,5` and `1,25` | could not read | a comma is read only as a thousands separator, so a decimal comma is never silently read as `35` |
| `1 250` | could not read | spaces are dropped between tokens, not inside a number |
| `5.` | could not read | a decimal point needs digits after it |
| `4 PM`, `4:40:30`, `4:40 p.m.`, `noon`, `24:00`, `13:00 PM`, `4:60` | could not read | the task lists `4:40 PM` and `16:40` only |
| `45 + 2:30 PM` | could not read | the task lists time plus number, in that order |
| `(12:00 PM - 9:00 AM) + (5:00 PM - 1:00 PM)` | could not read | adding two lengths is "anything else" in the task's rule |
| `(5:00 PM - 4:00 PM) - 90` | could not read | a length below zero has no written form |
| `7:00 PM + 1.5` | could not read | the task says a whole number |
| `5:00 PM + 3 hours * 2` | `11:00 PM` | the word makes its number 180 minutes, then the normal order applies |
| `3HOURS`, `SQRT(9)` | accepted | case is ignored for words, as it is for AM and PM |
| `10^20 / 10^10` | `number too large` | every step must stay below 10^15, not only the last one |
| `0.5^1000` | `about 0.000…0093` (about 300 decimals) | the 2 significant digits rule applied as written. The task has no text for "too small" |
| `7 x 8`, `2**3`, `√9`, `1e5` | could not read | not in the task's list |
| No `expression` argument, or not text | `{"error": "could not read the expression"}` | |

Two of these I would change if it were my call, and I have not, because the task's rule says otherwise: adding two lengths (the two-shift case, "9 to 12 and 1 to 5") and `4 PM` without minutes. Both are things a model is likely to write.

## 8. Files

**New**

| File | Holds |
|---|---|
| `Volocal/Tools/CalculateTool.swift` | the tool, its wording and its error texts |
| `Volocal/Tools/Calculator.swift` | reading, working out and writing. No dependency on the rest of the app |
| `Volocal/Tools/CalculatorNumber.swift` | whole numbers of any size and exact fractions |
| `VolocalTests/CalculateToolTests.swift` | the tests of section 10 |
| `VolocalTests/Resources/calculate-tool-section.txt` | the tool section of the prompt with both always-on tools, pinned |
| `validation/calc.sh`, `validation/calc-remote.sh` | the on-device checks of section 11 |

**Existing files edited, all because of registration**

| File and line | Edit |
|---|---|
| `Volocal/Pipeline/VoicePipeline.swift:151` and `:826` | register the tool after `search_memory`; one property that holds it |
| `Volocal.xcodeproj/project.pbxproj` | regenerated by `xcodegen generate` for the new files |
| `VolocalTests/ToolLoopTests.swift:407` | the pinned offer `["search_memory", "echo"]` becomes `["search_memory", "calculate", "echo"]` |
| `validation/t04.sh:134`, `validation/t04-remote.sh:116` | the pinned offer `["search_memory"]` becomes `["search_memory", "calculate"]` |
| `validation/c03-budget.sh:2, 8, 149-150, 168-169, 186-195` | the tool section now names two tools and is compared with the new pinned file. In the case that fits a few turns into 1,024 tokens, the reply setting drops by the token count of the new definition so the turns keep the room they have today. The assertion that some turns fit and some are dropped is not touched |
| `docs/ai/initial-spec.md`, section 4I | one paragraph: the tool, what it returns, that it is always offered |

`validation/t04.sh:138` and `t04-remote.sh:122` ("every call the model made is `search_memory`", for a memory question) stay as written. With two tools on offer that line now also tests which tool the model picks.

The `knowledge_search` plan (`lane/ks`) edits the same pinned lines. Whichever of the two lands second rebases onto the other's list.

## 9. Outside the scope and in the way

Reported, not changed.

**1. The memory tool loses its call threshold. `Volocal/Tools/NativeToolCalling.swift:50-52`.**
The measured threshold for `search_memory` (0.166) applies only when the offer is exactly `["search_memory"]`. Once `calculate` is always offered, that case never occurs in the app, and every turn uses the general threshold of 0.35. On the memory work's own table that is 15 of 42 memory questions calling the tool, against 38 of 42 today (`:41-45`). Those figures were measured with `search_memory` alone on offer, so the real numbers with two tools are unknown until measured.

The consequence: `search_memory` is called less often, and `validation/t04.sh` may fail, which blocks the merge. This file decides when the model calls a tool, which the task says not to change.

What I recommend, and will do only if you say so: add the case for the offer `search_memory` + `calculate`, with its threshold measured on the phone the way the memory work measured its own. That is one function, one constant, one phrase list and one test. The `knowledge_search` plan has the same item for its own offer.

**2. Whether today's model calls `calculate` at all is the same threshold.**
The model has not been trained on this tool. The on-device check (section 11) therefore does not depend on the model choosing to call.

**3. A malformed call never reaches the tool. `Volocal/Tools/ToolLoop.swift:108-110`.**
If the model writes a call with a wrong or missing parameter name, or names a tool that does not exist, the loop answers with its own plain text (`invalid arguments: …`, `unknown tool …`). That text is not the `{"error": …}` shape. The tool controls only what it returns once it runs.

**4. The registration line makes 19 on-device checks stale.**
`VoicePipeline.swift` is listed as covered code by 19 of the 51 validation scripts. By the run-only-what-changed rule all 19 run again on the phone. That is also right on the merits: every prompt the model reads now holds one more tool. Each script is capped at 10 minutes, so this is far past the 30-minute budget for one change. I will run them as one batch through a separate agent so nothing else waits on the phone. The `knowledge_search` registration will make the same 19 stale again when it lands.

**5. The mood instruction's tool sentence. `Volocal/Persona/PromptComposer.swift:27-29`.**
When `look` is on offer the sentence names only `look`. Otherwise it says "If a tool is needed to answer, call it first". Nothing changes here: a tool is already on offer every turn. Noted because it is the only prompt text besides the definition that speaks about tools.

## 10. Tests

One suite, `CalculateToolTests`. It needs no model, audio or hardware, so it runs in the Simulator while the code is written and on the iPhone at the gate.

1. Every row of the task's table and of the addition, through the tool's `run`, compared with the exact return line. 39 rows.
2. Every row of section 7.
3. The definition: the rendered tool line equals the task's JSON, byte for byte.
4. The tool section with both always-on tools equals the pinned file.
5. Never crashes: empty text, spaces only, 100,000 characters, 1,000 nested brackets, and 20,000 random strings from a fixed seed built from the tool's own characters. Each returns one line of JSON with exactly one key, `result` or `error`, and an error text from the task's table.
6. Through the app: a pipeline with a scripted model that writes one `calculate` call. The result message handed to the next pass is `{"result": "12.6"}`, and the reply is spoken.
7. The remote request carries the same definition.

## 11. On the iPhone

`validation/calc.sh` (local model) and `validation/calc-remote.sh` (the Mac server). No new debug commands. Each takes a few minutes.

1. The tools on offer are exactly `search_memory` and `calculate`.
2. The prompt the model read holds the task's definition line, byte for byte. On the remote path the request body holds it.
3. One real turn, "What is 15 percent of 84?": the model writes the call in its own format, the tool runs on the phone, the result is `{"result": "12.6"}`, and the spoken reply contains 12.6.
   Locally, the existing debug setting for the call threshold is set to 0 for this turn, so the first position is a call whatever today's untrained model would choose. The setting is put back afterwards. The model's own probability of calling at the app's threshold is recorded for you and not asserted.
   Remotely, the server's model decides for itself, and the sentence tells it to use the tool.
4. The same turn in Airplane Mode on the local path: the tool is offered and answers.

## 12. Order of work

1. Calculator and number code with the suite, in the Simulator. The registration edits and the two device scripts go to a second agent at the same time, since they touch different files.
2. Adversarial review, scope first: every behaviour traced to a line of the task or a row of section 7. Fix, review again until it passes, then `scripts/review.sh pass`.
3. Tests and the iPhone checks, once, on the reviewed code: the new suite, the suites whose files changed, `calc.sh`, `calc-remote.sh`, and the 19 stale checks as a batch.
4. `scripts/lane.sh integrate calc`, deploy main's build to the phone.
5. Report: branch, commit, files changed, and each row of "Done when".

## 13. Done when, mapped

| Task | Proven by |
|---|---|
| 1. Every row passes as an automated test | section 10, item 1 |
| 2. Empty, very long and random text returns an error without crashing | section 10, item 5 |
| 3. The app's existing tests still pass | step 3 of section 12, with the pinned lists of section 8 updated |
| 4. Branch, commit and files reported | step 5 of section 12 |
