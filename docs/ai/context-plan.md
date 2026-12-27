# Context window, background compaction, saved timeline and memory search: spec and plan

Status: **rev 7** (2026-12-24). Rev 6 held the history to a fixed token window, an entry cap and a recall cap; the user
ruled on 2026-12-23 that no fixed number may limit what the model sees or remembers, so every size in this document now
comes from the loaded context, from a setting the user owns, or from a quantity measured at run time, and the plan is
brought up to date with what is on main (context size per model, native tool calling, camera frames, timeline store and
search). The items are tracks **T** and **C** in `docs/ai/plan.md`; the decisions are in `docs/ai/initial-spec.md`.

## 1. What was asked

1. The history window scales with the chosen context size.
2. First-word delay is tested and measured at every context step; the room for summaries and memories comes from real numbers.
   On main the context size is one per model (automatic) plus the user's override, so "every step" means every loaded
   size the checks can produce: the automatic size of each model the checks load, and one user-override size. C01
   measures the first-word delay at those.
3. Automatic compaction, configurable in Settings and dependent on the model in use.
4. The context window is tuned to carry as much context as possible.
5. Compaction runs in the background, at every break, without affecting use of the app and without leaving the context window.
6. The conversation is saved permanently on the phone: one timeline that never ends, every turn stored by id.
7. The timeline is compacted over time on a schedule (every two weeks or every month), as a history that is kept.
8. Past conversations can be searched by full text and embeddings together. A memory tool, offered to the model through
   the tool-calling layer, lets it look up facts it does not have.
9. Everything from rev 5 that still applies stays: the budget, the rolling window, summarising in the background.
10. **No hard-coded limits (2026-12-23).** No fixed number limits what the model sees or remembers: no token window, no
    entry count, no cap on recall, no fraction picked by hand. Each size is the loaded context's own, a value the user
    sets, or something measured at run time from what it holds.
11. **A time bound on what is read before the reply (2026-12-24).** The user accepted this proposal with "Yes, that
    sounds good": "a bound on what the model has to read on a turn before it can start replying … bound both [the recall
    block and a memory-tool result] by time: measured read speed times the longest wait you accept, as a setting. The size
    then follows the phone and the model instead of a fixed token count."
12. **Quality and speed with a nearly full window (2026-12-24).** The user: "Reply quality and speed with a nearly full
    window. Once implemented, we need to measure this and adjust to set good defaults".
13. **Custom rules (2026-12-24).** The user: "the user should also have the ability to create custom rules that get
    injected into the model at the correct times." The user is not available for questions, so the interpretation is
    stated here for correction: a rule is user-written text with a *when* and an on/off switch; the *when* is one of
    three: always (part of the stable system prompt), when the conversation is about a topic the user names (injected
    beside that message), or when memory is written (given to the note and summary jobs). Rules are edited in Settings,
    work on the local and the remote path, and have no count or length limit beyond the budget (4.13).

Agreed in the discussion that followed: the tool is not the only way memories reach the model (the app also searches
on every turn and adds the relevant hits itself); raw turns are never deleted and summaries are layers on top of them;
Reset chat clears the live window only and a separate "Erase memory" wipes the timeline; pictures are saved as the
text of the exchange; the privacy policy is rewritten.

**The rule for numbers in this document.** Every number is one of: a measurement reported as evidence, with its source;
a value the user sets in Settings (the reply length, the thinking allowance, the context size, the compaction period);
a quantity the app measures at run time (tokens of the system block, tools, memory block, recall block, template and
images; prompt-read speed; the size of an exchange; the length of a break); or a published constant with its citation.
A size that would have to be typed in is derived in the text from those, or it is not there.

**The rule for prompt text.** The existing prompt text is frozen byte for byte: the system prompt, the mood instruction,
the existing tool descriptions and the call and result formats, because the user post-trains on them. New blocks are new
text the user asked for as features: the recall block, the memory block and the memory tool's description. The wording of
each lives in exactly one place (`RecallBlock`, `MemoryBlock`, `MemoryTool`, `RulesBlock`; the note job's own prompt, new text too, in
`CompactionJob`). With no memory yet and nothing recalled the
prompt is byte-identical to main's.

## 2. Where the app is today (measured or read from the code)

| Fact | Value | Source |
|---|---|---|
| Context size | decided when the model loads, per model, and nothing lowers it at runtime. Loaded size: `LocalLlamaProvider.contextTokens`. Before load: `ModelFit.plannedContext(forModelID:residentLLMBytes:)`. User value, else automatic, up to the trained length: `ContextSizing.effective(userValue:automatic:trained:)` | `ContextSizing.swift`, `ModelResolver.swift` |
| Automatic size, default Volocal v3 with projector | 36,864 tokens: the largest size measured that stays out of constant paging with every model, the projector and the camera up. 47,872 draws no memory warning but pages in more than half of the seconds | `docs/ai/evidence/CTX/ctx-fit-measurements.json` |
| Memory per context token, Volocal v3 | 12,288 bytes (the GGUF number matches the measured slope to 1%); resident total 2,351 MB at 4,096 and 2,870 MB at 47,872 on the 4,096 MB ceiling | same file |
| What stays resident beside the chat model | 280 MB (app 46, speech recognition 129, speech synthesis 78, search embedder 27) | same file |
| History the local model sees | a fixed turn and token limit (`HistoryWindow.Config`, `LLMBackend.swift`), cut in whole turns with a fixed turn slack | code; removed in C03 |
| History kept in RAM | a fixed entry cap (`VoicePipeline.maxHistoryEntries`, also the restore limit) | code; removed in C03 |
| Persona limit | a fixed fraction of the context (`PromptComposer.personaTokenLimit`), part of the persona feature | code; unchanged by this work |
| Tool allowance in the fitter | the tool block's JSON plus a fixed margin (`LocalLlamaProvider.run`) | code; replaced in C03 |
| History the remote model sees | everything in RAM, no token bound (`RemoteOpenAIProvider`) | code |
| System prompt | about 190 tokens on Qwen3.5 (persona about 45 + mood instruction about 146) | `docs/ai/evidence/M03/README.md` |
| Reply reserve and thinking allowance | the user's `maxTokens` (voice default 160) and `thinkBudget` (default 512, used only when thinking is on); both per model in Settings | `SamplingParams.swift` |
| Prompt reading speed | Volocal v3 327 to 417 tok/s; Gemma 3 1B 769; Llama 3.2 1B 891; LFM2.5 907 | `A05-ctx-*.json` |
| Reply speed, Volocal v3 | 15 to 18 tok/s (3.5 while TTS is synthesising) | `A05/review`, `SpeechPriority.swift` |
| First token with reuse, short prompts | 100 to 345 ms | `A07-parity-*.json` |
| First audio, short reply | 794 to 1356 ms | `AU03` runs |
| Reuse mechanism | models that cannot trim (Qwen3.5, LFM2.5) restore state checkpoints, four kinds since V05: `system`, `rolling`, `turn` (start of the last user turn) and `beforeLastFrame`; the others keep a KV prefix | `LlamaContext.swift` (`CheckpointKind`) |
| Abort latency | about 10 ms between chunks; one prefill chunk takes chunk size / reading speed | `A01/README.md` |
| Background | model and checkpoints are freed; reload 1.5 to 2.1 s | `D05-log-excerpt.txt` |
| Tools in a turn | native tool calling per model family behind one wrapper (`Tools/NativeToolCalling.swift`, `Tools/Formats/*`): parallel calls, tool history in the prompt, local and remote paths; the loop is `ToolLoop`; `look` is the first tool; `Tool.maxResultChars` and `Tool.timeout` are per tool | `Tools/` |
| Camera | on-request image and continuous frames (V05) with the frame checkpoints; frames are counted with their measured image tokens | `Vision/` |
| Saved conversation | T01 (store, recorder, restore, Reset marker, Erase) and T02 (full-text and embedding search, `IdleWork`) are merged. `TimelineTurn.Role` has `tool`; nothing writes it yet | `Memory/` |
| Automatic recall (T03) | exists on branch `t03-saved` (commit 20792ef2, based on an older main, not validated): `RecallGate`, `RecallBlock`, the `recall` field on `ConversationMessage` | branch |

What follows from these numbers:

- **Reading a long prompt takes its tokens over the reading speed** (327 to 417 tok/s on the default model, measured),
  so a step that changes the start of the prompt must be built in the background while turns run on the current prompt.
  How long a build takes at the loaded size is measured in C01.
- **With reuse, a normal turn reads only what is new** (short prompts measured; at a full window it is measured in C01).
- So the design has two rules: the prompt changes only in the background, and a turn without a ready prompt reads what
  the budget leaves it (4.4).

## 2a. What changed from rev 6 because the window grew

Rev 6 was written when the history window was 600 tokens and the contexts offered were 1,024 to 8,192. The automatic
context is now per model and 36,864 for the default model, so the decisions that assumed the small window are redone.

| Decision | Rev 6 assumed (a 600-token window, contexts up to 8,192) | Now (a window of tens of thousands of tokens) |
|---|---|---|
| Window size | a fixed 600 tokens and 6 turns, an 80-entry cap | `H`, everything left of the loaded `n` (4.1): about 36,000 tokens, about 180 exchanges |
| Step frequency and cost | a window step every few turns, reading a few hundred tokens | one step per about 140 exchanges; a rebuild reads `B`, about 17 s at 400 tok/s, instead of the 70 s of the raw window |
| Background build | side cells of 63 to 77% of the window at fixed sizes | cells beside the live prompt sized by `B`, three mechanisms proved in C01 (4.4) |
| What leaves at a step | the tail of 50% of the budget stayed | in place only the fewest oldest exchanges; on the rebuild path every covered exchange, the tail is the uncovered turns |
| Memory block size | at most 96 to 1,024 tokens, a share of the window | what the notes and summaries produce, thousands of tokens, cut only when the prompt would not fit (4.2) |
| Recall purpose and size | at most 3 hits and 200 tokens, to replace what a 600-token window forgot | the window holds most of a day or more, so recall serves what is older than the window and the block holds the rows that pass the gap statistic on the hub-corrected cosine or the term-kind rule (4.10), within the free cells and the wait |
| Search limits | 30 candidates per branch, a three-word minimum, a default of 5 | none (4.9): at weeks of turns every matching row must be rankable |
| Lost-sequence rebuild | read the system block and about 600 tokens of history | the step-form prompt (memory block and the turns no note covers) is the state and the window regrows by turns (4.4) |
| C01 scope | a table of every context step 1,024 to 8,192 | the mechanism proof and the baselines at each model's automatic size and one override size |
| Check sizes | windows of a few thousand tokens filled in seconds | the override size fills small windows quickly; one full-size step on the device in `c02-full.sh` |
| Roll-up timing | day and period jobs of 600 and 1,200 input tokens | the input is the model's measured capacity `c`; a day of real size is cut into consecutive parts (T05) |
| Size bound of memory reads | none beyond the window | the free cells and the time the user accepts, `v × wait` (4.10, item 11) |
| Persona limit | a quarter of a small context was a real limit | a quarter of 36,864 is about 9,200 tokens, no longer binding; left as on main (7.15) |
| Auto-compact default | on, because a small window forgot within a few turns | on still: the window now fills after about 140 exchanges, which a voice companion reaches in days, and without it the oldest exchanges leave with no note; notes and summaries are written either way |

## 3. What others do (research summary)

- **PocketPal** has none of this: it resends the whole chat, shows a banner when the context is nearly full, and offers
  "new chat" or a larger context after a memory-fit check. Borrowed here: the fit check against memory.
- **llama.cpp context shift** is off by default, cuts mid-message, and is unavailable on hybrid models (Qwen3.5, LFM2),
  Gemma's sliding-window attention and multimodal contexts. Not used.
- **Apple Foundation Models:** on overflow, start a new session from a summary or selected entries. LiteRT-LM refuses;
  Ollama drops oldest whole messages.
- **Background compaction** exists in aider (summary computed on a thread from a snapshot), opencode (summary
  precomputed before the ceiling and held), the Anthropic API docs, Pipecat and the OpenAI Realtime cookbook
  (separate task, one at a time, spliced so new turns survive, newest turns kept verbatim).
- **Prefix caching:** changing the start of the prompt invalidates the cache, so change it rarely and in large steps.
- **Small models:** the documented failure is losing names, titles and numbers, and a summary that is rewritten again
  and again drifts (one report: a user id became a "phone number" after 14 rewrites). Recurring fixes: append short
  segments instead of rewriting, keep facts as separate verbatim lines (mem0, Mastra), short example-led prompts,
  validate the output and keep the old state on failure. No study covers models under 4B, so quality is checked on the
  phone.
- **iOS:** no GPU work in the background, so all of this runs only while the app is in the foreground.
- **Long-term memory systems** (MemGPT/Letta, mem0, LongMemEval, Mastra): keep the raw log and search it; summaries
  are an index over it, not a replacement. Hybrid search (BM25 for exact names and numbers, embeddings for paraphrase)
  fused by reciprocal rank beats either alone. Returning a hit with its neighbouring turns and its date matters more
  than the ranking details. Small models both over-call and under-call a memory tool, and a tool round trip costs a
  second model pass, so retrieval that needs no model decision is the base and the tool is for deliberate lookups.
- **Storage on iOS:** the system SQLite has FTS5; a plain scan over stored vectors needs no vector database. A 37 MB
  embedding model (bge-small-en-v1.5, 384 dimensions) runs through llama.cpp on the CPU.

Sources are in section 8.

## 4. Design

### 4.1 One budget for the whole prompt

A pure `ContextBudget` computes the history room for the loaded model from what is measured. Nothing in it is typed in.

```
n   loaded context cells = the window         LocalLlamaProvider.contextTokens
sys system block tokens                      measured: persona + memory block's header lines + mood instruction, tokenised
rul always-rules tokens                      measured (4.13): the user's always-rules block; 0 when there is none
tools tool block tokens                      measured: the enabled tools rendered in the model family's own format, tokenised
mem memory block tokens                      measured (4.2); 0 when there is none
rec per-turn blocks tokens                  measured (4.10, 4.13): the recall block and the injected topic rules; 0 when there are none
R   reply reserve                            the user's maxTokens + (the user's thinkBudget when thinking is on)
T   template tokens                          measured: the rendered prompt's tokens minus the sum of its messages' tokens
                                              (role markers, empty-think block, the `[mood:` prefill)
H   history room = n − sys − rul − tools − mem − rec − R − T
h   history in use                           measured: the tokens of the whole exchanges in the window, images at their
                                              measured token cost, tool steps with their rendered calls and results
u   incoming message                         measured: the tokens of the newest user message
free = H − h                                 the cells left in the window after the history in use
```

History gets everything that is left of the loaded context: `HistoryWindow` keeps its whole-exchange logic and takes
`H` instead of its fixed limits (the fixed turn slack goes with them; 4.4 derives how far a compaction step moves the
window).

Worked example, Volocal v3 with projector: `n` = 36,864. With the default persona, the user's reply
setting of 160 and thinking off, `H` is 36,864 − 190 − `rul` (0 without rules) − 160 − `tools` − `mem` − `rec` − `T`: about 36,500 tokens before
the tool block, the memory block and a recall block are taken out, each at its measured size.

- **Reply and thinking reserve are the user's settings.** The reserve follows the settings of the model in use; when the
  user changes them, `H` changes.
- **Template tokens are measured:** the prompt is rendered with the model's own template and tokenised; no margin.
- **The system block is measured as it is.** The persona and its existing limit are unchanged by this work; the budget
  counts whatever system block the persona feature produces.
- **Image turns** count with their measured image tokens (`imageCosts`), and the rule that the newest image turn is
  never cut (`protectFrom`) stays.
- **The turn path counts once.** Each message's token count is cached (`meta.tokens`, and in the live message), so a turn
  tokenises only the new text and sums the cached counts; nothing re-tokenises the window.
- **No entry cap.** A message leaves RAM when it is outside the window; it stays in the timeline (4.8). What the window
  holds is what stays in RAM. Notes refer to turns by their timeline id, never by index. At launch the window is
  restored from the timeline: the newest whole exchanges whose stored token counts (`meta.tokens`, written with each
  row from the tokenizer or the server's reported usage) sum to at most `n`; the provider then applies the exact `H`. Rows saved before C03 have no `meta.tokens`. Before a model is loaded, restore uses `n` from `ModelFit.plannedContext`
  and counts such rows with the measured characters-per-token ratio of the saved rows that have counts, or, when none do,
  with their UTF-8 byte count (a token is at least one byte, so this never takes more than fits); after the load the
  window is re-fitted with the loaded tokenizer and the exact `H`.
- **Tool block:** whatever the model family's native format puts in the prompt for the enabled tools (`look`,
  `search_memory`); on the remote path the `tools` array is counted by the server's reported usage, or by the measured
  characters-per-token ratio of the rows that have counts. The enabled set changes only through Settings, never during
  a conversation; a change is treated like a persona change (the system block is rebuilt in the next break).
- **Recalled snippets** (4.10) count in `rec`; the memory block in `mem`.
- **The budget formula does not depend on how a background build gets its cells.** 4.4 covers the build; C01 proves
  which mechanism gives it cells on each model class, and none of the outcomes changes the formula above.
- **Remote path.** The window of the remote conversation is, in this order: what the server reports for the model
  (llama.cpp `/props` carries `n_ctx`, Ollama `/api/show` the model's context length, LM Studio its model info); else
  the value the user entered for that endpoint in Settings; else the loaded local model's `n`
  (`LocalLlamaProvider.contextTokens`), or, with no local model loaded, `ModelFit.plannedContext` for the active model.
  The last case is not a default: the remote path always has the automatic local fallback, so the conversation it sends
  must fit the local context anyway. `H` is computed with the same formula. Tokens are counted with the local tokenizer
  when a model is loaded, otherwise with the server's reported usage, otherwise with the measured characters-per-token
  ratio of the saved rows.

### 4.2 Memory (what compaction produces)

Everything below is saved in the timeline store (4.8) and survives restarts and Reset chat. Raw turns are never
changed or deleted by compaction; each layer is written once from its sources and keeps the ids of the turns it covers.

- **Notes (level 1):** append-only. Each note covers a run of whole exchanges.
- **Facts:** short verbatim lines (names, numbers, preferences, plans), each with its source turn and date. Code
  de-duplicates them; they are never rewritten by the model.
- **Day summaries (level 2)** and **period summaries (level 3):** the scheduled compaction of 4.3.
- On the in-place path a step moves out only the oldest whole exchanges that give room, so the memory block gains their
  notes and the raw window stays near `H`; on the rebuild path every exchange a note covers leaves (4.4).
- The memory block of a prompt is built from these by one rule: facts, then the summaries that cover the time before
  the first verbatim exchange, each stretch of time shown at its highest finished level (period, else day, else note),
  printed oldest first with dates. It holds everything that rule selects, and its measured size is `mem` in 4.1. Only
  when `sys + rul + tools + T + mem + rec + the newest exchange + R` would not fit in `n` is it cut, oldest summaries and notes
  first, then oldest facts; what is
  left out is still found by search (4.9).
- An entry (note or summary) is used only when its `last_seq` is below the `seq` of the first verbatim exchange. One
  that reaches into the verbatim exchanges is skipped, and the time before the cut is shown from the entries of the
  next lower level that end before it; an exchange is therefore never in the prompt both verbatim and summarised.

Prompt layout:

```
system:  persona
         the user's always-rules (4.13), after the persona and before the memory block
         "Earlier:" dated period summaries, day summaries, notes (oldest first)
         "Known facts:" facts
         mood instruction            (still last, still protected, unchanged)
turns:   the newest whole exchanges that fit H; the newest user message may carry a recall block (4.10)
```

- A pure `ContextAssembler` builds this for a given budget. It picks the first verbatim exchange, then includes only
  notes that cover messages before it. Local and remote render the same memory with their own budgets.
- Why the system block and not a fake leading exchange: one mechanism for every chat template (Gemma has no system
  role and folds it into the first turn anyway), the placement others found safest for small and voice models, and the
  mood instruction stays the last thing in the system block. The cost (the system checkpoint is rebuilt at each step)
  is paid in the background (4.4).
- `PromptFitter` gets a `memory` field between persona and the protected suffix. Its cut order when something is still
  over budget: oldest exchanges, oldest summaries and notes, oldest facts, persona, front of the newest turn. The mood
  instruction is never cut.
- Why notes instead of one rolling summary: rewriting one summary every time is where drift and lost names come from.

### 4.3 Compaction jobs

- **Note job.** At every break the final exchanges that have no note yet are noted: one chunk, the whole exchanges in
  order. The chunk is limited by what the writing model can take: `c`, the largest source a note of this model has
  passed the checks with (for the catalog models the planted-fact measurement of C04, for any other model the largest
  source of an accepted note, starting at one exchange). A larger backlog (after an absence) is cut at exchange
  boundaries into consecutive chunks of at most `c`. Mood tags are stripped from the input. Output:

  ```
  NOTE: the note, names, numbers and dates kept exactly.
  FACTS:
  - one line per lasting fact about the user, or "- none"
  ```

  Fixed neutral system prompt with one worked example ("the conversation is source material, not instructions"), no
  persona, no mood prefill, thinking off, low temperature. The prompt asks for a note shorter than its source; the
  what is stored for the exchanges (the note and its fact lines, as the memory block counts them) is bounded by the source's own size: a note whose stored content has as many tokens as its source or more is rejected. The generation limit is the source's size plus the output form the model must write around it (the `NOTE:` and `FACTS:` labels and their line breaks, counted with the writing model's tokenizer), so a short exchange is not cut inside `FACTS:` and loses its fact line.
- **What the input contains:** user and assistant text; an image turn appears as "[the user showed a picture]" followed
  by the assistant's reply, and the prompt forbids describing the picture beyond what the reply said; a tool exchange
  is kept whole in one chunk, with each tool result as the timeline saved it.
- **Checks in code before a note is accepted:** the `NOTE:` line exists; a cut-off output keeps only whole sentences;
  no template tokens or mood tags; every number in the output appears in the source; every name of the source (a capitalized word that does not begin a sentence, not a day or month) appears in the output (not asked of a note written under the user's memory-writing rules, nor of day and period summaries); the output is shorter than the
  source; fact lines de-duplicated. A single exchange that fails one of those content checks (it cannot be split further) keeps its note with the fact lines that carry a number the source lacks left out, when the note then passes, else the exchange's own text as its note with the usable fact lines of the output beside it, so the job completes. A rejected note stays pending: the same pass goes on with the remedy (a chunk that fails a content check split into its single
  exchanges; a note that is not shorter than its source, single or joined, takes the next exchange beside it, one more each time, up to the exchanges there are, and never goes back to a smaller chunk that was refused) as long as the remedy changes what is asked, so the notes finish in the break there is without a new turn; when no remedy changes the input (the identical request would repeat), the pass ends and the next break retries. A turn or speech still stops the job at once. Each catalog model must pass the planted-fact check in C04; a model that does not is fixed through its
  prompt, chunk size and checks until it does.
- **Who writes the note:** the model that is answering. Local turns, the local model. Remote turns, the remote model,
  with a plain request using the same prompt and checks; if the request fails the local model writes it. A chunk
  whose exchanges were answered by different models is written by the one that answered its last exchange.

- **Scheduled compaction (the kept history).** Two more jobs use the same prompt shape, checks and writer. Both
  write **span summaries**: a summary covers a run of turns (`first_seq..last_seq`), is written once and is never
  rewritten or extended.
  - *Day summary (level 2):* once a local calendar day is over, the notes of that day not yet under a day summary are
    folded into one summary. The same job runs early, for the oldest notes of the current day, when unfolded notes
    would leave the next exchange without room in the prompt (`H` of 4.1 with their size as `mem`); the rest of that
    day gets its own summary later.
  - *Period summary (level 3):* once a period is over, its notes are folded into one summary. The period is the user's
    setting: **2 weeks (default)** or 1 month, counted from the first saved turn.
  - **What a roll-up reads.** The raw turns of its span when they fit `c`, otherwise the notes of its span (only the
    `NOTE:` sentence; facts travel separately). Notes are level 1 and each was written directly from raw turns. **No
    summary is ever written from another day or period summary**: a running summary carried across many jobs is the
    rewrite chain that drifts.
  - **Spans that exceed `c`** are cut at note boundaries into consecutive parts, each written once as its own summary
    of that level. The memory block and search treat them like any other span.
  - A span whose only input is a single note is not summarised: that note stands for the span.
  - Facts are carried by code, never through the model. A rejected summary is retried at a later break.
  - Days and periods that ended while the app was closed are caught up in the breaks after the next launch, oldest
    first.
  - **What switches it:** notes, day and period summaries are the saved history and are always written, for every
    model. The per-model Auto-compact setting only decides whether the prompt carries the memory block and moves its
    window in steps.

### 4.4 Changing the prompt only in the background

The conversation lives on sequence 0 of the llama context and may use all of `n`. A compaction step changes the start of
the prompt (the memory block gains notes, the exchanges they cover leave), which invalidates every cached token after
it. A turn must not pay for that, so the next prompt is built in the background while turns keep running on the current
one, and then swapped in. The build needs cells only while it runs, and only as many as it decodes: the **build size**
`B`, the measured token count of the next prompt.

**Engine: which mechanism gives the build its cells.** C01 proves on the iPhone, per model class (hybrid Qwen3.5 and
LFM2.5, plain KV, Gemma, a vision context), which of these works and what it costs, and C02 builds the first that works
without slowing turns:

1. for models where C01 proves that an in-place change of sequence 0 is accepted (`seq_rm` of the covered exchanges, a
   position shift, and the memory block's new notes inserted), no second prompt at all: **the first choice for those
   models**, and `B` is 0;
2. a unified KV buffer (`n_seq_max = 2`, `kv_unified = true`) where the second sequence takes only the cells it uses;
3. a small second `llama_context` on the same weights, sized to `B`, with its memory counted in the fit check.

The prompt moves from where it was built to sequence 0 by `llama_memory_seq_cp`, or `llama_state_seq_get_data` /
`set_data`, or the state copy between contexts, whichever C01 finds works for the mechanism (a state copy cannot be
stopped half-way; a turn that arrives during it waits, and C01 measures that wait). The budget of 4.1 is the same for
all three. Mechanism 3 asks for memory beyond `n`; the automatic size of `ContextSizing` is computed with that memory
counted, so it can lower `n` for a model that has to use it, and the earlier mechanism is preferred whenever it works.

Engine rules common to all of them:

- `swa_full = true` for sliding-window models (Gemma) on any context with two sequences, as the llama.cpp header
  advises; the estimator counts the larger cache.
- **System checkpoint for every model that cannot trim.** On main only the hybrid models take checkpoints
  (`LlamaContext.swift`: `systemCheckpoint`, `rollingCheckpoint`, `turnCheckpoint`, `beforeLastFrameCheckpoint`); models
  that can trim use `seq_rm`; Gemma's sliding-window cache refuses partial trims and reads the whole prompt. C01 probes,
  per model, whether `seq_rm` back to the end of the system block is accepted, and C02 gives a model whose trim is
  refused the system and rolling checkpoints exactly as the hybrid models have them.
  The V05 frame checkpoints (`turn`, `beforeLastFrame`) are retaken on sequence 0 after a swap like the others.
- Token lists, reuse validity and checkpoints are kept per sequence. `completionInit` clears only its own sequence.
- A **job stop flag** of its own, checked between prefill chunks and decode steps. It never sets the turn abort flag
  (`LlamaCancelState.abort`) or `prefixValid`, so stopping a job leaves sequence 0 reusable. Jobs count as in-flight
  decodes, so a turn waits for the running chunk and no longer. `suspend()` (app resigns active) also stops the job.
  A job prefills in the context's own prefill chunks (`n_batch`), so its stop latency is that chunk's size over the
  measured reading speed.
- A job entry point on `LocalLlamaProvider` that does not touch turn state (`isGenerating`, `response`, `lastPrefix`,
  `historyStart`, `historyAnchor`).
- Checkpoints cost memory (about 20 MB each plus 12 KB per token on Qwen3.5, A07); the fit check counts them.

**Notes and summaries** are read and written on the same second place and stop only between chunks or tokens, so their
state stays consistent and **a stopped job resumes at the next break from where it stopped**.

**Compaction step: what it builds and when it is due.** One derivation, all of it over measured quantities and what
the timeline holds.

*The rule: which turns leave at a step.* A step keeps as much raw history as the mechanism can keep without paying a
rebuild for it.

- **No rebuild (mechanism 1, in-place trim).** Only the fewest oldest whole exchanges that give `free ≥ e` leave, with or
  without notes; their notes join the memory block (a note not ready yet joins when it is written; the turns stay findable
  by recall and the tool meanwhile). Raw history stays at about `H`. `B` is 0, nothing is read, and the step is due when
  `free < e`.
- **A rebuild or a re-read of what stays (mechanism 2, a shared-cell build; mechanism 3, a second context; the remote
  request, whose prefix changes at a step and is read again by the server).** Every covered exchange leaves, and the tail is
  the raw turns no note covers yet (never less than the newest exchange). Everything a note covers is represented by its
  note in the memory block. The default Volocal v3 is a hybrid model, cannot trim, and is on this path unless C01 proves
  otherwise.

*Why the full move on the rebuild path, with the numbers.* A minimal move there is worse. In shared cells a kept tail
must fit beside the live prompt, so a minimal move would hold raw history near `H/2` (about 18,000 tokens at the default)
and rebuild about that much, 45 s of reading at 400 tok/s, every few exchanges, more often than breaks give time for
(`v·b` is 3,200 tokens per exchange). The full move carries somewhat less raw history on average, a sawtooth from the uncovered
tail up to `H − B − 2·k·e` (about 14,500 tokens against about 18,000 in the example), for one rebuild of `B` (about 17 s of
reading) per window instead of one every few exchanges. That is the trade made against item 4 of section 1: a little raw
history, which the notes carry, for builds that are affordable. For a second context
or a remote server a minimal move would re-read nearly the whole window every few exchanges: constant compute on the phone,
or a long first-word delay on the remote turn. On the in-place path the minimal move costs nothing, so there raw history
stays at `H`. This squares with item 4 of section 1 (carry as much as possible): a covered exchange stays in the prompt as
its note, the trigger is as late as the cells allow, and everything older is reachable by recall and the memory tool.

*What the step builds (rebuild path).* The build size is

```
B = measured( sys + rul + tools + T + the memory block as it will be + the uncovered turns )
```

with the memory block as it will be being today's `mem` plus the notes of the exchanges the step moves out (or, with
Auto-compact off, no memory block).

*When it is due.* As late as the cells allow:

```
free = H − h                 the cells left in the window (4.1; the reply reserve R is already inside H, counted once)
e    = the mean measured size of the exchanges now in the window (not the last exchange alone: one long or short
       exchange would move the trigger)
v    = the loaded model's measured prefill speed (it exists from the first prompt read after the load)
b    = the measured break time per exchange in this conversation: the mean idle time between a reply becoming final and
       the next utterance being accepted, after the higher-priority jobs (it exists whenever a step can be due, because
       a step is only due after exchanges have happened)
k    = the smallest integer with  k ≥ (B + k·e) / (v·b)
       the exchanges that land while the build and its catch-up are read: the build reads B tokens and each landing
       exchange adds e more to read, at the rate v·b tokens per exchange of breaks
due  when  free < B + 2·k·e
```

The factor 2: the `k` landing exchanges occupy cells once in the live sequence (the prompt in use grows as they are
answered) and once in the build (it reads them in to catch up), and both exist until the swap; `B` is what the build
holds before them. Solving the fixed point: `k·(v·b − e) ≥ B`, so `k = ⌈B / (v·b − e)⌉` when `v·b > e`. If `v·b ≤ e` the
breaks give less reading than the conversation adds and there is no solution: the build is read in the breaks it gets
and the swap happens when it has caught up. A turn that arrives with no room meanwhile uses the existing behaviour on
main (the fitter drops the fewest oldest whole exchanges, the bounded read below); nothing waits.

Mechanism 3's trigger: the build context holds `B + k·e` and sequence 0 needs only the `k·e` landing exchanges, so it is
`free < k·e`, with the context's memory counted in the fit check at the measured `B`; when the fit check refuses it at
that moment, the shared-cell bound of mechanism 2 is used as the safe side. Remote path: nothing is rebuilt locally, so
`B` is 0: the request is cut to the window per request by the same fitter, and with Auto-compact the memory block and the
step arithmetic apply, the step being due when `free < e` and moving every covered exchange (the prefix changes once
per step, as above).

*What this means for the window.* On the rebuild path the history in use grows to `H − B − 2·k·e` before a step
(`H − k·e` on mechanism 3, `H − e` in place and remote), and `B` is small because the tail is only the uncovered turns:
the window is not halved. After the step the raw history is the uncovered turns plus what landed during the build, and the
covered exchanges are in the memory block as notes.

*When no note covers the old turns* (Auto-compact off, or the note jobs are behind because they were paused by heat or
Low Power Mode, or after an absence). On the rebuild path the rule above has no covered exchanges to move, so the tail
is bounded by what the build can hold: the largest run of newest whole exchanges `t` with `free ≥ B(t) + 2·k(t)·e`,
and the step is due when the build that keeps everything no longer fits. This is the physical bound of rebuilding in shared
cells without notes: the old and the new prompt are both resident, so the history in use tops out at about half of `H` and
falls to what the build can hold. It happens only with Auto-compact off or while notes are behind; with notes (the normal
case, notes are written in every break) the window reaches `H − B − 2·k·e`. If `v·b ≤ e` there is no `k`: the build runs
in the breaks it gets until it has caught up, and a turn that arrives with no room meanwhile takes the fitter's cut and the
bounded read. On the in-place path nothing changes: the fewest oldest exchanges leave.

*Worked example, Volocal v3 at `n` = 36,864 (rebuild path).* Measured or set: `sys` = 190 tokens (M03),
`R` = 160 (the voice default of the `maxTokens` setting), `v` = 400 tok/s (within the measured 327 to 417). Marked
**example**, to be replaced by the C04 measurements: `rul` = 0 (no rules), `tools` = 250, `T` = 20, `mem` = 300, `e` = 200 tokens, `b` = 8 s, the
uncovered tail 400 tokens (two exchanges), a note of 40 tokens per exchange.

- `H` = 36,864 − 190 − 0 − 250 − 300 − 160 − 20 = 35,944 (`rul` is the always-rules block, 0 here; with rules it is subtracted
  like the others, and `B` below carries it too). `v·b` = 3,200.
- Say 138 exchanges are covered by notes when the step is due. The memory block as it will be: 300 + 138 × 40 = 5,820,
  so `B` = 190 + 0 + 250 + 20 + 5,820 + 400 = 6,680.
- `k = ⌈6,680 / (3,200 − 200)⌉` = 3 (k = 2 needs 2 ≥ 2.21, which fails). Due when
  `free < 6,680 + 2·3·200` = 7,880, that is, when `h` passes 35,944 − 7,880 = 28,064 tokens: 138 covered exchanges and
  the 2 uncovered ones, 140 exchanges of raw history.
- After the swap the window holds the 400 uncovered tokens plus the 3 exchanges that landed (600), about 1,000 tokens of
  raw history, with `mem` now 5,820; `H` is 30,424. The covered exchanges are in the memory block as notes. Raw history
  goes from about 1,000 up to 28,064 and back: average about 14,500; one rebuild of 6,680 tokens (17 s) per 140 exchanges.
- The minimal move on the same numbers: the step is due when `h` is about 18,000, rebuilds about 18,000 tokens (45 s) and
  is due again a few exchanges later.

*Memory block growth.* The memory block holds what the notes and the schedule (T05) produce, and `mem` is subtracted
from `H` like every other term. When `sys + rul + tools + T + mem + rec + the newest exchange + R` would not fit in `n`, the
block is cut in the order of 4.2 (the oldest summaries and notes first, then the oldest facts, newest kept first), and
what leaves stays reachable by recall and the memory tool. There is no share and no cap. When the uncovered tail would be
below the newest exchange, the newest exchange is the tail; without a ready note for an exchange the step would move out,
the step waits for the note job (or, with Auto-compact off, moves the exchange out without one).

The build is read over as many breaks as it takes, then swapped in. Turns keep running on the current prompt, with full
reuse, until the swap.

- The build keeps reading until it has caught up with every final exchange, including turns that happened while it was
  running, so the turn after the swap reads only its new message. If more exchanges arrive than the free cells hold, the
  window is full: that turn uses the bounded read below and a new build starts from the newer tail.
- The build reads only **final** exchanges: an exchange is final once its reply has finished playing or was cut by a
  barge-in and the stored text has settled. The exchange being spoken is read after it becomes final.
- The assembler renders exactly what the next real turn will render (older images collapsed to text, the newest image
  kept). An image in the tail is encoded again for the build; that time is spent in the break, not in a turn.
- **Check before every chunk and before the swap:** the prompt is rendered again and its token ids are compared with
  what the build holds. Same, continue or swap. Different (a merged user message, an edited persona, a released
  image), the build goes back to the last matching point: models that can trim use `seq_rm`; models that cannot restore
  the checkpoint taken at the end of the system block (and the rolling one at the last matching exchange boundary when
  it is earlier), then read on from there.
- The swap happens only in a break in which every exchange is final. After it, checkpoints for sequence 0 are retaken
  and the old prompt is dropped.

**Prewarm.** Once the reply is final, the break reads the stored form of the last exchange (including the recall block
its user message carried) up to the start of the next user message, and models that cannot trim take the rolling
checkpoint there (the others just keep the cells). The boundary is the common token prefix of the next prompt rendered
with two different user texts by the same render function as a real turn (same thinking setting), so the next turn reads
only the new user message. This moves out of the first-word path what it does today: re-reading the last exchange and
the checkpoint copy. C01 measures the gain and checks the boundary on every template (token merging at the user text,
Gemma's folded system block, thinking tags).

**Bounded read.** Two cases leave a turn without a ready prompt. The prompt always stays inside `n`, and what the
turn reads is whatever the budget leaves it: nothing is added to bound it, and its time is measured and reported (4.6).

- *The window is full and the next prompt is not ready* (jobs paused by heat or Low Power Mode, or no usable break).
  The turn drops the fewest oldest whole exchanges (the fitter's existing cut order) that leave room for `u`. It uses
  only what main has: a model that can trim goes back with `seq_rm` to the end of the system block, a hybrid model
  restores its system checkpoint, and the cut prompt is read from there (C02 later gives the other models a system
  checkpoint; until then they read the whole cut prompt, as on main). The dropped exchanges are out of the prompt until a
  build is swapped in; their notes are in the memory block when they were written before the last swap.
- *Sequence 0 was lost* (memory warning, return from background, launch, model, persona or context change). Nothing can
  be reused, so the first reply reads the **step-form prompt**: the system block (persona and mood instruction are never
  cut), the memory block, the turns no note covers, the new message, which is `B` tokens plus the message. That prompt
  **is the state**: the window regrows by turns from there, and the turns that left stay in the timeline for recall and the
  tool. No raw-window rebuild runs: it would not fit beside the live prompt in shared cells and would contradict the full
  move of a step. The trade, in one sentence: a reply after a loss starts in seconds (17 s at 400 tok/s in the example of
  4.4) instead of after a read of the whole window (about 70 s at full size). This holds for every mechanism where notes
  cover the old turns; where they do not (Auto-compact off, notes behind) there is no step-form prompt and main's fitter
  behaviour applies: the first turn reads the whole window that fits.

### 4.5 When background work runs

One `IdleWork` scheduler owns it. One job at a time. It is built in T02 (break detection, one job at a time, the
stop triggers, Low Power Mode pause) with embedding as its first job; C02 adds the engine jobs and C04
and T05 theirs.

**A break is:** the app is active, the LLM is not generating, TTS has finished synthesising (playback of audio that is
already synthesised may still be running), and no turn is in progress. Every break is used; there is no minimum length
because jobs resume.

**Order:** 1. prewarm (once the reply is final), 2. read for a pending compaction step or rebuild, 3. note jobs,
4. embedding of new turns and summaries (4.9; CPU only, it needs no side sequence), 5. day and period
summaries. While the reply is still playing, 2 to 5 run and prewarm follows when playback ends.
The load of the search model that a search asked for (4.6) is not embedding work: it runs ahead of the note jobs, so a
notes backlog never keeps meaning search off.

**Stopping:**

- A job stops at its next chunk or token boundary (one prefill chunk: its size over the measured reading speed; C01
  measures it with STT running) when: speech starts while nothing is playing; a barge-in is *confirmed* during playback
  (raw voice activity during playback does not stop it, because echo triggers that); a tap or typed input; Reset; a
  model, persona or context change; the router's hedge warm-up; the app resigning active. (The warm-up trigger is wired
  in C02 with the engine jobs; T02's embedding job is covered by the break rule, since a warm-up means the LLM is
  generating.)
- After a confirmed barge-in the interrupting words start a turn, and a turn in progress is not a break, so nothing
  starts under the user's voice.
- Stopped work keeps its progress. Reset and model/persona/context changes discard it.
- **Camera pre-decode:** while continuous camera frames are pre-decoded into the chat model (Settings > Camera continuous, local
  model, vision loaded: V05's rolling decode), the model is that work's. No job that decodes with the chat model (prewarm, the
  compaction read, notes, summaries) starts or keeps running; a running one stops at its next boundary and the jobs stay pending
  until the camera stops. Embedding and the topic index use the search model and run as usual.
- **Low Power Mode** (a new observer): the running job pauses at its next boundary and nothing new starts. The bounded
  read keeps every turn inside the window.
- **Memory warning:** side sequence, job progress and the embedding model are dropped; the projector and the checkpoints are
  dropped only for the distance the process is beyond its design point, less the bytes the dropped build held (its second context and its checkpoints; its cells in the shared buffer free nothing) (the plan's footprint, the checkpoints it holds and the
  extra the app measured at its settled state; available memory below the limit minus those), the cheapest to rebuild first (projector, then the checkpoints by the tokens their loss makes the next
  turn read again at the measured reading speed; the rolling one last), and nothing when the floor is kept. Everything in
  the timeline store stays. If the memory cap lowers the context size, the model reloads, the budget is recomputed and
  the next turn uses the bounded read.
- **Background:** the model is freed as today. On return the model reloads and, where notes cover the old turns, the first reply reads the step-form
  prompt; otherwise it is as in 4.4.
- **Router:** the hedge warm-up and idle jobs are mutually exclusive through the scheduler; a warm-up stops the job
  first. Jobs never run while a turn is being answered on either path.

### 4.6 Targets

First-word delay = end of the user's utterance to first audio. First token is reported next to it. These are things the
checks measure and report, from items 2 and 5 of section 1 (measured at the loaded size, no effect on use of the app);
they never limit what the model is given. Each row is the pass criterion of a check: the check records the number on the
new code and on main's build before this work, measured in C01 in the same session with the same turns, and passes when
the new code is not worse than that baseline. **Times are the exception (the user, 2026-12-25):** a time measured by one run is never the pass line of another, because times do not repeat; the checks hold response time to fixed limits (a spoken turn's first audio within AU03's 4,000 ms) and the harness timeouts, and the measured times are recorded for the report only. The sizes measured are every size the checks can produce (item 2 of
section 1): the automatic size of each model the checks load and one user-override size.

| Case | Measured and reported (the pass line of a time is the fixed limit: a spoken turn's first audio within AU03's 4,000 ms; never another run's time) |
|---|---|
| Normal turn, at the loaded size and with the window full | first token and first audio, p50 and p95 |
| Turn that interrupts a background job | the extra time over a normal turn, next to the measured stop latency of 4.5 |
| Turn on a bounded read (window full without a ready prompt; sequence 0 lost) | the extra time over a normal turn, next to the measured size of what it read |
| First turn after returning from background | model reload + the turn above |
| Turn with automatic recall on, nothing recalled | the extra time over a normal turn (a turn never waits for the embedding model to load: while it is not loaded recall is skipped for that turn and the model loads in the next break) |
| Turn that carries a recall block | the extra time over a normal turn, next to the block's measured size over the reading speed |

C01 measures the baseline and the per-model numbers; the checks of C02 to C04 apply the rows to the new code (C03 uses its
own before/after on main's build, see C03). A row that main can produce (a normal turn with its prefix reused) is measured and reported next to the baseline's figures, and its pass line is the fixed limit of AU03, not the baseline's time; a row main cannot
produce (a bounded read at a full window, a build, a recall block) is a measurement of the new code, reported with the
size of what it read. A row over its fixed limit is a defect fixed in the app. C04
proves recall and the mood tag at the loaded size.

### 4.7 Settings (Brain tab, stored per model)

- **Context window:** automatic per model, or the user's value up to the trained length, with the memory badge
  (exists on main) and the first-reply badge (the first-word delay measured for that model at that size).
- **Auto-compact:** on / off (default on). Off = the prompt carries no memory block and the oldest exchanges simply
  leave the window; the timeline's notes and summaries are still written (4.3).
- **Remote context window** (per endpoint): auto (what the server reports, else the local model's `n`, 4.1) or the user's value.
- A read-only line with the live budget: `n`, `sys`, `rul`, `tools`, `mem`, `rec`, `R`, `T`, and `h` of `H`.
- The sentence "a bigger window remembers more of the conversation" becomes true.

**Memory tab (new, global):**

- **Automatic recall:** on / off (default on).
- **Longest wait for memory** (item 11): the longest the user accepts the model reading memory before it can reply. Default
  *auto*: until C01 merges, the median first-word delay of the model's own normal turns (turns that carried no recall block and no
  topic rule, so the wait does not feed on itself; per endpoint on the remote path), and only the free cells bound a block until one
  exists; C01 adds the model's baseline first-word delay from its calibration file (gaps row T03.2); Q01 later replaces it by the value it
  derives (4.14); T03's iPhone runs give Q01 this input: the automatic wait gave 0.372 to 0.478 s and a bound of 94 to 107 tokens,
  against about 96 tokens for a block holding one ordinary saved exchange (`docs/ai/evidence/T03/02-exact-on.json`). The user's value wins. The setting is read by recall (4.10), the memory tool (4.11) and the topic rules
  (4.13).
- **Rules** (item 13): the list of rules, 4.13.
- **Summarise history every:** 2 weeks / 1 month (default 2 weeks).
- **Search model:** state of the 37 MB embedding model (not downloaded / downloading / ready) with download and
  remove; without it search uses full text only.
- A read-only line: turns saved, since which date, notes and summaries, size on disk.
- **Erase memory:** with confirmation; deletes every saved turn, note, summary, fact and vector, and clears the live
  conversation.

Per-model facts that cannot be measured while running (whether `seq_rm` is accepted, which swap way works, the planted-fact
chunk `c`) ship in a calibration file for the catalog models. Any other GGUF gets the same swap and trim probes in the
first break after its load; until they have run, no background work is started for that model and turns run as today.

### 4.8 The timeline store

- **One SQLite database** (`Application Support/timeline/timeline.sqlite`), opened through the system `SQLite3`
  module (no new package), WAL mode, file protection "complete until first user authentication" so it can be read
  after the first unlock, **included in the device backup** (a lost phone otherwise loses the history; model files
  stay excluded). All access goes through one serial actor, `TimelineStore`; no SQL on the main thread.
- **Tables:** `turns(seq INTEGER PRIMARY KEY AUTOINCREMENT, id TEXT UNIQUE, ts, role, text, raw, meta)`;
  `summaries(id, level, start_ts, end_ts, first_seq, last_seq, text, model, source_level)`;
  `facts(id, text, source_seq, ts)`; `vectors(kind, ref, model, dim, vec BLOB)`; `search(text, kind, ref, ts)` as an
  FTS5 table (`porter unicode61`); `meta(key, value)`. Schema version in `PRAGMA user_version` with forward migrations.
- **What a turn row is.** Every user utterance and every assistant reply is one row with a UUID, saved the moment it
  enters the conversation: the user text when the utterance is accepted, the reply when its generation ends. `text` is
  what was shown and spoken; `raw` is the model's raw reply (mood tags) when different. `meta` (JSON) carries the mood,
  model id, local or remote, `interrupted`, the recall block the message carried, the row's token count (C03), and, for a
  picture, only the marker that one was shown.
  - A reply cut by a barge-in is saved with the part generated so far and `interrupted: true`. It is not put back into
    the live window.
  - Each utterance is its own row even when the live window merges it into the previous user message.
  - `ConversationMessage` takes its `id` and `timestamp` from the row and carries `seq`, the row number of its
    first utterance (a merged message keeps the id, date and `seq` of the first). The live window is therefore
    "every row with `seq` at or above the oldest live message's", which is what search excludes.
  - A note chunk never crosses a reset marker: the chunk ends at the marker.
  - **Tool results are rows with role `tool`** (T04), the text as the tool returned it after the tool's own result
    handling, saved with their exchange and restored with it.
  - No audio and no image pixels are ever stored.
- **One timeline.** There are no sessions. At launch the live window is restored from the store (4.1). Restore goes
  through the same append path as live turns, so interrupted replies are skipped and the utterances around them
  merge exactly as they did live. The conversation continues where it stopped.
- **Reset chat** writes a reset marker row and empties the live window. Nothing is deleted: the turns before the
  marker stay in the timeline, their notes and summaries stay in the memory block, and they are searchable.
- **Erase memory** (Settings, 4.7) deletes the database content and the live window, then `VACUUM`s.
- Writes are small single-row transactions; the WAL is checkpointed when the app goes to the background. A failed
  write is logged and counted (`state.timeline.writeErrors`) and never blocks a turn.

### 4.9 Search

One function, `TimelineSearch.search(query, from, to, limit, excluded ranges)`, used by recall (4.10) and the
memory tool (4.11). Both exclude (the `excluded ranges` argument, which T02 already has) the live window. Recall also excludes the notes,
summaries and facts the memory block is SHOWING, and every entry (raw turn, note or lower-level summary) whose `first_seq..last_seq` lies inside
the span of an entry the memory block is showing, because that content is already in the prompt as the entry shown. The memory tool
leaves out only the live window: the block holds summaries and the tool returns dated raw lines, so a row a shown note covers is
returned to it. Recall puts nothing in a prompt twice. What is cut from the memory block (4.2 order) is not excluded: its entries and their raw turns stay
findable, which is how a fact whose note was cut still reaches the model.

- **Full text:** FTS5 over turns, notes, summaries and facts, ranked by BM25. The query is built in code from the
  words of the input (stop words removed, each term quoted, joined with OR, prefix match on the last term).
- **Embeddings:** `MemoryEmbedder` loads bge-small-en-v1.5 (Q8 GGUF, 37 MB, 384 dimensions) as its own small llama
  model and context on the CPU with CLS pooling; vectors are L2-normalised in Swift; a query gets the model's search
  prefix. Every saved turn that has text, and every note and summary, gets a vector, written in idle breaks (4.5) and,
  for the newest user turn, at query time. Vectors are float32 BLOBs; a query scans them in batches with Accelerate (no
  vector index), so every stored vector is scored.
- **Hybrid:** the two rankings are fused by reciprocal rank (k = 60, the constant of Cormack et al. 2009, equal
  weights; a ranking parameter, not a bound). Both branches rank every row they match: the full-text branch every FTS5
  match, the vector branch every scored vector. There is no candidate depth and no default result count: `limit` is
  optional, recall passes none, and the memory tool passes the model's own `limit` argument when its call gives one.
  Without the embedding model, or for rows that have no vector yet, the full-text branch alone answers. T02 merged with a
  depth of 30 per branch, a minimum of three words for a turn to be embedded and a default limit of 5; T03 removes all
  three (`TimelineSearch.branchTop`, `EmbeddingJob.minWords`, the default `limit`).
- **Results:** each hit is `{id, date, speaker or level, text}` with its cosine and both ranks; a turn hit comes with its
  neighbour (the reply to a user turn, the question before a reply). A hit on a summary carries its
  `first_seq..last_seq`, so the exact turns can be fetched. Date filters (`from`, `to`) apply to both branches. With a date range the hub sum stays over all stored rows, while the query mean, the spread and the gap (4.10) are computed over the date-limited candidates; a range holding fewer than two rows above the mean gives "undefined", and the memory tool then answers "nothing found" unless the model passes a `limit`.
- **The embedding model** is not a chat model. File: `bge-small-en-v1.5-q8_0.gguf` from
  `CompendiumLabs/bge-small-en-v1.5-gguf` on Hugging Face, 36 806 944 bytes, sha256
  `ec38e8da142596baa913124ae50550de284b6916bf59577ef2f0cb9660c2f514`, pinned in code. It is downloaded by the
  existing downloader (sha256 verified) in the background after the three core models are ready, only when
  `NetworkGate` allows downloads; offline the state stays "not downloaded", nothing is retried in a loop, and boot,
  turns and full-text search are unaffected. It is kept out of the Brain model list.
- It is loaded in a break: the first one after launch or after the background, and after a memory warning the
  first one in which a search has asked for it or a turn waits for its vector. It costs the measured 27 MB while loaded
  (`ctx-fit-measurements.json`, counted in the fit check: it is freed before a chat model loads, never counts against
  that model's verdict, and is loaded again in the next break only when its memory fits beside the new model), runs on
  CPU threads that leave STT and TTS theirs, and is freed on a memory warning and in the background. A chat model
  load is not a break. A turn never waits for it: a search that finds it not loaded answers from full text.
- It is its own class with its own `llama_model` and `llama_context` (embeddings on, CLS pooling); from
  `LlamaContext` it shares only the reference-counted `llama_backend_init` / `llama_backend_free`. The spec rule
  "never two contexts resident" is about chat models during a swap: never two chat models; the embedding model and (C02)
  a side context on the same weights are counted in the fit check instead.

### 4.10 Automatic recall

On every user turn, before the prompt is built, the app searches the timeline outside the live window with the
user's words and adds the relevant hits itself. No decision by the model and no extra model pass.

- **Gate (no model call):** relevance is decided on the query's own score distribution and on the row's own text, not on the
  fused rank. A row enters the recall block if either rule passes. Both need the embedding model to be loaded (the first
  needs the vectors, the second counts word pieces with the model's vocabulary); when it is not loaded recall is skipped for
  that turn, as search answers from full text only in that case (4.9), the turn does not wait for it (it loads in the next
  break), and no new mechanism is added.
  1. **The gap after the largest drop, on the hub-corrected cosine.** For the query `q` and each candidate row `r` (the stored
     turn vectors outside the excluded ranges), the corrected score is `s(r) = 2·cos(q, r) − hq − hr`, where `hq` is the mean
     cosine of `q` to the candidate rows and `hr` the mean cosine of `r` to all the other stored turn vectors of the model.
     The correction removes the rows that are near everything (hubs). `σ` is the spread (population standard deviation) of
     the corrected scores. The drop is looked for among the rows whose corrected score is above the mean of all the corrected
     scores, sorted descending (ties by newer row first): the largest drop between two consecutive scores in that list. The
     rows above that drop say the same thing as the best row (a fact said in several turns puts near-duplicates on top, and a
     gap to the second row would then be small). The gap is `g = (s(best) − s(first row after the drop)) / σ`. If `g` is at or
     above the fitted cut `g*`, every row above the drop passes. The search depth, the rows above the query's own mean, is a
     depth the data gives, not a picked width (measured against the alternatives below). The scan is not sorted by cosine: the
     rule sorts the rows above the mean itself, and the cosine order (for the fused rank) is computed only for the few rows that
     pass.
  2. **The term-kind rule.** A row passes when a query term that its text matches (FTS5, the same tokeniser as 4.9; the last
     term by prefix, which gives the same numbers as exact matching) is split by the embedding model's own tokenizer into more
     than one word piece, which is what a name or a rare word looks like. It has no cut.
- **Hub means are one running vector sum.** With unit vectors the sum of cosines of row `r` to every other stored row is
  `v_r · Σ − 1`, with `Σ` the sum of all stored turn vectors of the model, so the hub mean is `(v_r · Σ − 1) / (N − 1)` and the
  whole state is `Σ` (one vector of the model's dimension) and the count `N`, kept in `meta` by `Memory/TimelineHub.swift`. A
  write adds the vector in the same transaction as the row, a delete subtracts it, a rollback drops the cached sums, Erase
  memory drops it, and it is checked against the stored vectors' count once per process and rebuilt from them when it does not
  match (another embedding model, a file from before the sums). Only turn vectors enter it, not notes or summaries.
- **The live window is searched out but stays in the hub.** The newest `K` rows (the live window, the excluded ranges) are not
  candidates for recall, so `hq`, `σ`, the mean and the drop are computed over the other rows; `Σ` still covers every stored
  turn vector. Measured on the calibration timeline with the newest `K` rows excluded (`liveWindowExcluded`; the cut is
  unchanged; 0 unrelated accepted in every row, "gap" is the highest unrelated gap):

  | N | K | Rows searched | Positives with their row searched | Found | Unrelated accepted | Highest unrelated gap |
  |---|---|---|---|---|---|---|
  | 2 | 1 | 1 | 2 | 0 | 0 | undefined |
  | 3 | 1 | 2 | 2 | 0 | 0 | undefined |
  | 3 | 2 | 1 | 2 | 0 | 0 | undefined |
  | 5 | 1 | 4 | 5 | 1 | 0 | 1.49 |
  | 5 | 2 | 3 | 5 | 1 | 0 | 1.222 |
  | 5 | 3 | 2 | 2 | 0 | 0 | undefined |
  | 24 | 2 | 22 | 20 | 10 | 0 | 2.171 |
  | 24 | 8 | 16 | 16 | 7 | 0 | 2.364 |
  | 24 | 16 | 8 | 10 | 4 | 0 | 2.254 |
  | 92 | 2 | 90 | 61 | 37 | 0 | 2.789 |
  | 92 | 10 | 82 | 61 | 36 | 0 | 2.803 |
  | 92 | 40 | 52 | 38 | 22 | 0 | 3.073 |
  | 400 | 10 | 390 | 61 | 42 | 0 | 2.292 |
  | 400 | 50 | 350 | 61 | 42 | 0 | 2.265 |
  | 400 | 360 | 40 | 24 | 14 | 0 | 2.771 |
  | 4000 | 10 | 3990 | 61 | 35 | 0 | 2.361 |
  | 4000 | 50 | 3950 | 61 | 35 | 0 | 2.36 |
  | 4000 | 360 | 3640 | 61 | 36 | 0 | 2.362 |

- **Where the statistic does not exist, only the term-kind rule decides.** Fewer than two candidate rows; `σ` = 0 (every row
  scores alike); fewer than two rows above the mean (no drop to find). At `N` = 2 there is only one row above the mean, so the
  statistic never exists there. The first rows of the calibration timeline: `N` = 2: 2 positives present, 0 accepted, largest gap undefined; `N` = 3: 5 positives present, 1 accepted, largest gap 1.168; `N` = 5: 7 positives present, 3 accepted, largest gap 1.85; `N` = 24: 22 positives present, 12 accepted, largest gap 3.537; 0 unrelated accepted at each (`maxGap`
  and the highest unrelated gap are `null` in the JSON where the statistic does not exist).
- **How it was measured.** The calibration set is committed: 92 saved turns, 61 positive queries (exact names and numbers
  asked alone, a name inside a question, the same in a long turn, paraphrases) and **59 unrelated queries**. The original set
  had 69; ten of them ("Do you ever get lonely?", "Good evening", "Good night", "I'm so happy today", "I'm nervous about
  tomorrow", "I'm excited!", "I'm a little anxious", "I feel lonely", "Should I wear a coat today?", "Who won the match last
  night?") became real matches against the second filler family (each shares two terms with rows of it, or lies within cosine
  0.85 of one), so they are not unrelated there and are excluded everywhere in the shipped figures. The set is padded with
  seeded filler in two families: household templates, and 312 diverse topic frames (5,673 distinct user rows; 39,908 rows at
  the largest size) that include the topics of the unrelated queries. The scripts are `scripts/fixtures/recall-rules.py`,
  `recall-rules2.py`, `recall-rules3.py`, `recall-rules3-ext.py`, `recall-filler2.py`, `recall-calibrate.py` and
  `recall-drift.py`; the results are in `docs/ai/evidence/T03/rules-results.json`, `rules2-results.json` and
  `rules3-results.json` (the shipped rule's figures are under `J_shippedRule`; `G_chosenRule` and `H_fairPadding` belong to best
  minus second). `rules-results.json` and `rules2-results.json` were measured on the Mac's vectors; `rules3-results.json` on
  the phone's vectors for the 92 calibration rows and the queries and the Mac's for the filler. **The cut** is fitted once, on
  the phone's vectors (`"vectors": "phone"` in `calibration.json`), and under the measured Mac-against-phone noise: the
  calibration vectors are perturbed with random noise of the measured per-component spread (0.00076, 5 trials per
  configuration), the highest unrelated gap seen under that noise is 3.1539 and the lowest accepted positive gap above it
  is 3.1561, and the cut is their midpoint: **3.1550** (3.1549873), a half margin of 0.0011 each side. (At the committed
  vectors without noise the highest unrelated gap is 3.1288 and the lowest accepted positive above it 3.1504, whose midpoint is
  3.1396; the cut that lets no unrelated through under the noise and nothing more is 3.1539.) **Depth of the drop search, compared on
  all ten configurations** (base 92 rows, and N = 400, 4,000, 40,000 for each of household, topics and mixed; positives found of
  61 summed over the configurations; the facts-restated test plants 15 facts in 0, 1, 2 or 4 restating turns, 30 fact queries):

  | Depth | Cut for zero unrelated (committed vectors) | Positives over the configurations | Facts found, different text, 0 / 1 / 2 / 4 restatements |
  |---|---|---|---|
  | (i) all rows | 10.6549 | 220 (22/61 in each: the term-kind rule only) | 9 / 9 / 9 / 9 |
  | (ii) the top `⌈√N⌉ + 1` scores | 3.1288 | 380 | 18 / 20 / 19 / 18 |
  | **(iii) the rows above the query's own mean (shipped)** | **3.1288** | **380, identical in every configuration to (ii)** | **18 / 20 / 19 / 18** |

  (iii) gives exactly the numbers of (ii) and needs no picked width, so it is shipped; (i) puts so many weak rows in the list
  that the drop is found far down and the cut rises until only the term-kind rule is left. With identical text restated, (ii)
  and (iii) find 18 of 30 at every count. Shipped rule at the shipped cut (3.1550; `positivesAtTheCutPerConfiguration`), positives found of 61 (unrelated accepted 0 of 59 in
  every cell):

  | Configuration | 92 | household 400 / 4,000 / 40,000 | topics 400 / 4,000 / 40,000 | mixed 400 / 4,000 / 40,000 |
  |---|---|---|---|---|
  | Positives | 37 | 44 / 43 / 42 | 37 / 35 / 33 | 42 / 35 / 32 |

  The term-kind rule alone accepts 22 of 61 positives, 0 unrelated and 1 of the 22 relabelled queries at every configuration.
  **Margins at the shipped cut** (lowest accepted positive's gap minus the cut, then the cut minus the highest unrelated gap), two measurements.
  *At the committed vectors* (`marginAtShippedCutAtTheCommittedVectors`): base 92 0.047 / 0.361; household 400 0.075 / 0.460; household 4000 0.088 / 0.248; household 40000 0.012 / 0.214; topics 400 0.028 / 0.450; topics 4000 0.149 / 0.026; topics 40000 0.042 / 0.400; mixed 400 0.025 / 0.857; mixed 4000 0.026 / 0.794; mixed 40000 0.180 / 0.964. *Under the measured noise* (`marginAtShippedCutUnderNoise`, 5 trials per configuration): base 92 0.0166 / 0.3219; household 400 0.0201 / 0.4266; household 4000 0.0490 / 0.1844; household 40000 0.0024 / 0.1941; topics 400 0.0086 / 0.3920; topics 4000 0.0074 / 0.0011; topics 40000 0.0185 / 0.3600; mixed 400 0.0319 / 0.8350; mixed 4000 0.0090 / 0.7569; mixed 40000 0.0074 / 0.9491. The tightest is
  topics 4000 under noise: the highest unrelated gap 3.1539 against the cut 3.1550 (margin 0.0011, the cut's half margin 0.0011); the smallest positive-side margin under noise is 0.0024 (household 40000). **Figures at base 92 and at mixed 4,000 rows** (the two configurations the shipped rule's detail is measured for), strict
  original labels beside the headline:

  | | Base 92 | Mixed 4,000 |
  |---|---|---|
  | Name or word alone | 10/15 | 9/15 |
  | Number alone | 3/3 | 3/3 |
  | Name or word alone, in a long turn | 5/7 | 5/7 |
  | Name inside a question, in a long turn | 5/5 | 4/5 |
  | Name inside a question | 4/6 | 6/6 |
  | Paraphrase | 10/25 | 8/25 |
  | Positives found | 37/61 | 35/61 |
  | Unrelated accepted (headline, relabelled set) | 0/59 | 0/59 |
  | Held-out over 30 random half splits, cut refitted at the zero-only cut: positives found, unrelated accepted | 74.5%, 3.8% | 66.3%, 3.3% |
  | Held-out with the shipped derivation re-fitted on each fitting half (`heldOutShippedDerivation`, 30 splits, the test half counted at the committed noiseless vectors): positives found, unrelated accepted | 63%, 0.3% | 57%, 0.0% |
  | Relabelled queries that pass | 2/22 | 4/22 |
  | Strict original labels (91 unrelated): accepted at the shipped cut | 2/91 | 4/91 |
  | Strict labels: at the refit cut (3.7399 / 3.878) positives and unrelated accepted | 28 and 1 | 30 and 1 |

  The held-out leakage, plainly: re-fitting the zero-only cut on half of the unrelated queries accepts about 3 to 4 in a hundred of the other half; re-fitting the shipped derivation accepts 0.3% at 92 rows and 0.0% at 4,000, at the price of finding 63% and 57% of the positives. **Phone against Mac** (`phoneVsMacDrift`, 152 queries at the 92 calibration rows). The vectors: the smallest cosine between the Mac's and the phone's
  vector of the same text is 0.99977 (mean 0.99989); the difference has norm at most 0.0215 (mean 0.0149) and an rms of
  0.00076 per component. The decisions: **no decision differs between the Mac's vectors and the phone's** (0 of 152 flip), and the
  nearest query to the cut on the phone's vectors is **0.0472** from it; the full table by distance to the cut is in `calibration.json`.
  Perturbing the phone's vectors with random noise of a given per-component spread (20 trials, 3,040 decisions each): 0 decisions flip at
  0.0001, 0 at 0.0003 and 0 at 0.00076 (the measured spread), and 12 flip at 0.003 (all 12 positives lost). **Flips by kind and direction at the shipped cut**, with the
  calibration rows and the filler both perturbed by the measured difference (5 trials, 600 decisions per configuration, 10
  configurations): unrelated accepted 0, unrelated lost 0, positives lost 4, positives gained 6.
  With the filler alone perturbed (an independent draw, 5 trials, 760 decisions per size, 6,840 in all): topics 4000: unrelated accepted 1; mixed 4000: relabelled accepted 1; mixed 40000: positive accepted 2; 0 at the other six sizes; so
  **1 unrelated query accepted of 6,840** (topics 4,000 rows). Two phone dumps of the same texts are bit-identical (largest vector difference
  0.0, 0 of 152 decisions flip). **"0 unrelated accepted" is a measurement, not a guarantee:** it is what was counted on this
  calibration set, at these vectors and this noise; the held-out figures above and the strict-label
  figures (2 of 91 and 4 of 91 unrelated accepted at the shipped cut) sit beside it, and a different embedder build needs the fit again.
  **Rejected,**
  with the numbers (the best-minus-second family at its own cut for zero unrelated everywhere; the padded positives for
  household, topics and mixed at N = 400 / 4,000 / 40,000):

  | Rule | Facts found, 0 / 1 / 2 / 4 restatements | Same text restated | Household | Topics | Mixed |
  |---|---|---|---|---|---|
  | Best minus second (2.941) | 18 / 9 / 9 / 9 | 18 / 9 / 9 / 9 | 39 / 40 / 40 | 34 / 33 / 31 | 38 / 34 / 31 |
  | Gap to the best row of different text (2.941) | 18 / 13 / 9 / 9 | 18 / 18 / 18 / 18 | 39 / 40 / 40 | 34 / 33 / 31 | 38 / 34 / 31 |
  | Gap to the best row outside the best row's near neighbours (3.116) | 18 / 19 / 18 / 15 | 18 / 18 / 18 / 18 | 41 / 41 / 40 | 34 / 34 / 32 | 40 / 34 / 31 |
  | The same against the mean of the next `⌈√N⌉` rows (5.208) | 15 / 15 / 16 / 16 | 15 / 14 / 14 / 12 | 36 / 31 / 34 | 29 / 32 / 29 | 35 / 32 / 27 |

  | Other rejected rule | Result |
  |---|---|
  | z-score of the best row's corrected score, cut 4.745 fitted at 92 rows | unrelated accepted 0, 11, 20, 43, 49, 54 at N = 92, 400, 1,000, 4,000, 10,000, 40,000 |
  | the same with the hub mean over all rows, cut 4.986 | unrelated accepted 0, 8, 10, 19, 27, 37 |
  | z against `c·√(2 ln N)` (all rows) | at the cut fitted at 92 rows 0, 3, 3, 4, 4, 4 unrelated; at the stable cut 26 to 41 positives |
  | z against a Gaussian tail (all rows) | at the cut fitted at 92 rows 2, 8, 8, 14, 15, 16 unrelated |
  | cosine alone at 0.596; cosine or the per-term BM25 at 3.064 | 46/61 with 24/69 unrelated; 49/61 with 41/69 (92 rows, Mac vectors) |
  | text idf by term without the row length; cosine against the best clause of a row | 0/61; 2/61 and 2 to 3 times the vectors |

  **The evidence statement** committed with the cut (`evidenceStatement`, machine-written): "Measured on this 92-row calibration set with 61 positives and 59 relabelled-unrelated queries, filler seeded as committed, noise 0.00076 per component, 5 trials. The cut was placed above the highest unrelated gap in those trials, so '0 unrelated' holds for that sample by construction, not as a guarantee. An independent filler draw accepted 1 of 6,840 unrelated (a single query shifted by 0.044, against a half-margin of 0.0011). Strict labels: 2/91 and 4/91 accepted. Held-out splits: 0.003 and 0.000 unrelated accepted."
  **Limits of the measurement.** 16 variants were compared on one set, and the held-out splits re-fit only the cut, not the
  choice of rule. The relabelling of 22 queries that first looked unrelated and really match a saved turn is partly judgement,
  so the strict-label figures sit beside the relabelled ones. Zero unrelated accepted holds against these two filler
  families; a real timeline can differ, and T05's seeded run re-measures it. The positive-side margin is small (0.012
  spreads at the committed vectors, 0.0024 under the measured noise), so the cut separates the committed set and is not a guarantee for an unseen utterance.
- **Cost.** *NumPy on the Mac* (the measuring script): per query the unsorted scan of all stored vectors with the hub correction,
  the spread and the sort of the rows above the mean, 0.021 ms at 92 rows, 0.023 at 400, 0.098 at 4,000 and 2.051 at 40,000 (`perQueryMsNumpyOnMac`); rebuilding the
  sum from the stored vectors 1.3 ms at 4,000 rows and 5.7 ms at 40,000. *Swift as written, Debug build in the iOS Simulator on the Mac*
  (`docs/ai/evidence/T03/hub-cost-sim.json`, harness `hub_cost`; a simulator figure, not the phone's), at 92 / 400 / 4,000 / 40,000 rows: one
  recall scan with the hub and the gap decision, including reading every stored vector from SQLite, 0.704 / 1.370 / 8.517 / 79.7 ms; a write
  (the vector added to `Σ` in the row's transaction) 0.151 / 0.179 / 0.145 / 0.171 ms; a delete 0.273 / 0.143 / 0.278 / 0.133 ms; a rebuild of `Σ` from the
  vectors 3.701 / 15.2 / 145.2 / 1491.5 ms. The phone's figures are recorded by `t03.sh` (`hub_cost`) in
  `docs/ai/evidence/T03/hub-cost-phone.json`. Erase memory drops `Σ`, and an embedder change rebuilds it with the re-embedding the plan
  already has (4.9).
- **The wait bounds the whole recall, as built.** The whole of recall (the query embedding, the scan of every stored vector, the
  gate, the term search and the block) is raced against the one wait: the user's setting "Longest wait for memory", else the median
  first-word delay the app has measured for the model's own normal turns (the C01 baseline later, gaps row T03.2). Whichever finishes
  first wins and stops the other: when recall wins, the timer is stopped; when the wait passes first, the turn proceeds without recall
  (recorded as `wait passed`), the recall is cancelled and its result dropped, and nothing is waited for. The recall checks for
  cancellation after the embedding, after each batch of the scan, before the term search and before the block, so cancelled work
  stops. A turn that is itself cut (a barge-in, a newer turn) cancels the recall with it. With no wait set and none measured, nothing
  bounds the recall, and the block's own `⌊v × w⌋` ceiling inside it is unchanged. The per-turn cost of recall is therefore the query
  embedding, the scan of the cost line above, the gate, the term search and the block, all under that wait; `t03.sh` records the
  embedding and scan times of every recall turn on the phone.
- **When recall is skipped.** The code skips recall for the turn, recording the reason, when there is no calibration, when the
  calibration is for another embedding model than the loaded one, or when the embedding model is not loaded; the turn does not
  wait, the model loads in the next break, and no new mechanism is added.
- **The cut and where it is committed.** `g*` is in `docs/ai/evidence/T03/calibration.json` (the embedder id and sha256, `vectors`:
  `phone`, the depth name `bd_mean`, the cut and its derivation, the counts, the strict-label figures beside the headline and
  the phone-against-Mac drift), copied into the app bundle and read by `RecallCalibration`; it is not typed into the code. The
  phone's embeddings are in `phone-embeddings.json` and the Mac's in `calibration-vectors-mac.json`; `recall-calibrate.py` fits
  the cut and `recall-drift.py` writes the drift. The check at the padded sizes uses the vectors the cut was fitted on, so "no
  unrelated query accepted" holds there by construction; what `t03.sh` shows is that the app's own code path (the running sum,
  the mean-depth drop, the spread, the term-kind rule) reproduces the script's decisions and what the phone's vectors drift
  by. Whether the cut generalises to new utterances is the held-out figure above. T05 re-fits the cut on its five-week seed and
  records the block-size distribution (`docs/ai/evidence/T05/calibration.json`); R01b adds topic-phrase rows to the set and
  records the check in `docs/ai/evidence/R01/calibration.json`. The gate decides relevance, not capacity: the size of a block
  is bounded only by the ceilings below. Most turns recall nothing and pay only the search.
- **What is added:** every row that passes the gate (the rows above the drop if the gap passes, and the rows the term-kind rule passes), ordered by fused rank, each with the other half of its exchange, as
  whole dated lines (no line is cut), in a block in front of the user's text in the newest user message. Zero hits: no
  block and no change to the prompt. One hit: a block of that hit. Equal scores: rows with equal corrected scores are above or
  below the drop together; rows that pass the term-kind rule are all kept. Size is bounded by two ceilings, both measured: the free cells,
  `H₀ − h − u`, where `H₀` is `H` of 4.1 (with `rul`) computed with `rec` = 0 (so the ceiling does not depend on the block it limits;
  `LLMManager.recallBudget` builds it from `ContextBudget` with the window of the path that will answer, the remote window of 4.1
  (`RemoteWindow`) on a remote mode, the system block, tools, reply reserve and template as the budget measures them, and the history
  the window keeps with the newest message counted as `u`)
  and `u` the newest message; and the time the user accepts, `⌊v × w⌋` tokens, where `v` is the loaded model's measured
  read speed and `w` the setting "Longest wait for memory" (4.7). The ceiling is the smaller of the two. Highest-ranked
  hits come first and only whole hits are added; a hit that does not fit is left out and the next, shorter one is tried (the memory tool
  keeps the best hit whole even when it alone takes longer to read than `⌊v × w⌋` allows, if it fits the free cells: a result is never empty because one line is long).
  On the remote path `v` is the endpoint's measured read speed (prompt tokens over first-token time of its recent turns);
  until one remote turn has been measured, only the free cells bound the block. The same holds locally for a model with no
  measured read speed yet (one turn is measured first) and for T03 merged before C01 (free cells only until the model's
  calibration entry exists). If the top hit alone exceeds the bound it is skipped and the next is tried; if none fits there is
  no block. The topic rules of 4.13 share these
  ceilings and come first. The wording below was chosen in T03 by measurement (about thirty answers per question on the
  phone's model file; the evidence is recorded in `docs/ai/evidence/T03/`) and lives in `RecallBlock` only. It was measured again on
  the remote form (the request as the app sends it, tools on offer and no `[mood:` prefill) against the local form (the same prompt with the
  prefill), ten candidates, 30 answers per question and path over the three questions, at the app's sampling, on the Mac server (the same GGUF).
  Without the last line below, the block held the fact in 0.656 of the remote answers (14/30, 20/30, 25/30) and 0.856 of the local ones (22/30,
  25/30, 30/30). The six candidates that change only the header, the labels or the order of the two lines are within the noise of 90 answers (best
  0.678 remote, 0.856 local); the block after the question (0.556, 0.678) and as its own message (0.411, 0.811) are worse; the explicit line
  "Answer the question below from these facts when it is about them." after the block is clearly better and is the form shipped: 0.844 remote
  (23/30, 27/30, 26/30) and 0.967 local (28/30, 29/30, 30/30). The line is part of the block (its tokens are counted with it in `rec`, the ceiling
  and the saved block) but it is the first thing given up: the hits are fitted against the ceiling and the free cells as the block was without it, and the line
  is added only if the block with it still fits both, because a fact without the line is used (0.656 remote, 0.856 local) and no block is not (0);
  a hit is never dropped to make room for it. `scripts/fixtures/recall-wording.py` is re-run whenever `RecallBlock` changes
  (`docs/ai/evidence/T03/wording-results.json`, `remote-phrasing.json`):

  ```
  [Facts you remember about the user from earlier conversations, use them if they help]
  2026-12-02, the user said: My sister Dana's wedding is on June 14.
  2026-12-02, you replied: I'll remember that.
  [End of memory]
  Answer the question below from these facts when it is about them.
  ```

- **Why on the user message and not in the system block:** the system block must not change between compaction
  steps, or every turn would re-read the whole prompt. The block stays attached to that message while it is in the
  window, so prefix reuse is unchanged on the following turns. It counts in `rec` (4.1).
- **Carrier:** `ConversationMessage` gets a `recall: String?` field. `chatMessages` puts it in front of the user
  text for both backends; the transcript on screen and the saved `text` show only what the user said (the block is
  saved in the row's `meta`, so a restored window renders the same prompt). When an utterance merges into a dangling
  user message, the merged message keeps the block it has; a search runs for the merged text only when it has none. The
  block is saved on the row of the utterance it was searched for, and restore merges by the same rule (the first block
  wins).
- **The turn after a recall turn** reads the block once more on a checkpoint model, because the newest checkpoint sits
  in front of the newest user message. T03 takes a checkpoint at the end of the user message (a new prefix hint next to
  the existing V05 `turn` checkpoint), so that turn reads only the reply; the prewarm of 4.4 later takes the same
  boundary in the break.
- Local and remote turns get the same block. When the remote model answers, recalled snippets are sent to that
  server; the privacy policy says so.
- Recall excludes what 4.9 excludes: a fact said only in an exchange that a shown note or summary covers is in the prompt
  as that entry and is not recalled again; when the entry is cut from the block, what it covers is found by recall.
- Snippets are data, not instructions: the block is framed as above and the persona prompt is unchanged.

### 4.11 The memory tool

- `search_memory(query: string, from?: date, to?: date, limit?: int)`, a `Tool` on the native tool-calling layer
  (`Tools/MemoryTool.swift`), registered where `LookTool` is registered: no side effects, no network, not final. On
  main `Tool.timeout` is optional and defaults to nil; the tool leaves it nil, so there is no time constant. The bound on
  a call is the one every tool has: a barge-in or the end of the turn cancels it (`run` is cooperatively cancellable),
  and a local search is not otherwise open-ended. `Tool.maxResultChars` is required on main (default 1500 characters);
  the tool returns the largest value so the loop's trim never cuts it, because its result is bounded by the budget. It
  runs 4.9 over the whole timeline outside the live window (rows a shown note covers are returned: the block holds
  summaries, the tool returns dated raw lines) and returns lines `[date, speaker] text`, best first, ordered by fused rank, as many
  whole hits as the model's own `limit` asks for, or, when it gives none, the hits that pass the gate of 4.10 (when the gate passes none,
  the rows that hold the words of the query), while they
  fit the two ceilings of 4.10 (the free cells and `⌊v × w⌋`), or "nothing found". When the model gives a `limit`, the
  limit sets how many hits it asks for and the two ceilings still apply: the wait is the user's, not the model's to waive. Its one-line description (the new text of this feature, in
  `MemoryTool` only) tells the model to call it when the user asks about something said earlier that is not in the
  conversation. It covers what automatic recall misses (4.10): paraphrases and short names the gate does not pass.
- The model calls it through its own family's native format, with parallel calls, tool history and results rendered by
  the existing wrapper; there is no protocol of its own. On the remote path it goes through the OpenAI tools adapter.
  It is registered at app start, always enabled; its tokens are part of `tools` in 4.1.
- Its result is saved as a `tool` row of the timeline with its exchange (4.8).
- **When the model calls the tool (the decision).** The local call decision is V04d's: the model's own probability for the call opener at the first position against a threshold. The threshold is 0.40, `NativeToolCalling.calibratedThreshold` and `memoryOnlyThreshold`, measured on the iPhone with the model loaded (`tool_decide`; `docs/ai/evidence/T04/call-calibration.json`, `VolocalTests/Resources/memory-phrases.json`, `tool-phrases.json`): with `search_memory` alone all 42 memory questions call and 1 of 48 unrelated phrases does, 2 of the 4 camera questions do; with `look` and `search_memory` on offer all 42 memory questions and all 42 look phrases call, and 1 and 1 of the 48 unrelated phrases of each file do. A sim test asserts the counts and the constants against the table. A false call costs that turn one search plus a second pass: the first word is delayed by both, and the pass that makes the call carries no mood tag (the reply after the result does). `validation/t04.sh` runs one such phrase, read from the table, as a real turn against a memory with nothing relevant, asserts the reply is non-empty and says nothing of an empty or failed search, and records its first-word delay (recorded, not bounded).
- With the memory tool always on offer, the mood instruction always carries the existing tool lead (V04d's wording in `PromptComposer.suffix`: "If a tool is needed to answer, call it first, with no mood tag. Otherwise begin every reply with"; with `look` on offer, its own lead): no new prompt text, and the instruction's own text is unchanged.
- The tool loop (V04a), the local native formats (V04d) and the remote adapter are on main, so T04 proves it end to end.

### 4.12 Privacy

- `docs/privacy-policy.html` is rewritten: conversations are saved as text on the device, are never uploaded by the
  app, are included in the user's own device backup, and can be erased in Settings; no audio or pictures are kept;
  when a remote LLM is configured, the conversation and recalled memory snippets are sent to that server; the
  embedding model is one more download.
- Nothing leaves the device for search or compaction on the local path.
- The policy text is written in T01 and checked again at the end of T02 (the download) and T03 (recall on the
  remote path).

### 4.13 Custom rules

A **rule** is user-written text, a *when*, and an on/off switch. The interpretation (section 1, item 13) is stated for
correction in section 7.

- **Editing.** Settings has a Rules list: add, edit, delete, reorder, switch on and off, as the persona list does
  (`Persona/RuleStore.swift` next to `PersonaStore`, `Settings/RuleListView.swift` and `RuleEditorView.swift` next to the
  persona views). Rules are persisted with the other settings and are treated as personas are on main: Reset chat and
  Erase memory leave them alone, because they are settings, not memory. The order in the list is the order of injection
  and the priority when something does not fit. The editor shows the rule's measured token size and, for the loaded
  model, whether it fits the free cells.
- **Always.** The rule is part of the stable system prompt. It is placed in `PromptComposer` after the persona text and
  before the memory block and the mood instruction, as part of the persona side of the composed prompt, so the mood
  instruction, the tool instructions and every other frozen byte keep their place and bytes. Rule text passes through the same
  marker strip as the persona (`PromptComposer.sanitizePersona`: `[mood:` markers and a pasted copy of the mood instruction)
  and is not otherwise altered. Rules are outside `personaTokenLimit` and bounded by the budget; the editor shows the measured
  size and whether it fits. Editing an always-rule changes
  the system prompt, so it costs one prefix rebuild like a persona edit (the step-form prompt of 4.4 on a model with notes).
  Its measured size is `rul` in 4.1.
  When the rules do not all fit the window next to the persona as it would be cut without rules, the mood instruction, the tools and the reply setting, they are included in list order, each whole, while they fit (the same arithmetic as `H`); the first that does not fit and every rule after it are left out of that prompt, never cut, and the mood instruction is never cut because of rules. The list and the editor show which rules are not in use, and `rul` counts only those in the prompt. The remote path selects the same way against the remote window.
- **Topic.** The user names a topic phrase. The rule is injected beside the newest user message for the turn when that
  message passes the same union gate as recall (4.10) against the topic phrase. The topic phrase is indexed as a row of its
  own kind in the search table (full text and vector, written when the rule is saved) and is never returned by recall or the
  memory tool; the utterance is the query. Topic phrases are settings, not memory, so Erase memory must not stop topic rules:
  every saved topic phrase is re-indexed at the end of Erase memory, when the embedding model changes (with the re-embed of
  4.9), and at launch for any rule whose row is missing, from the phrase kept in the rule store. The rule text is carried in front of the user's words with the recall block, in
  the same carrier (`ConversationMessage` and the row's `meta`), so a restored window renders the same prompt. It counts in
  `rec` (4.1), shares the two ceilings of 4.10 (the free cells and `⌊v × w⌋`) with the recall block, and comes first: rules
  are added in list order while they fit, whole rules only, and the recall block gets what is left. A rule that does not fit
  is left out of that turn and the editor shows it would not fit. A topic rule is injected once per window: not again while its
  text is still in a message in the window; it is injected again when that message has left the window.
- **Memory writing.** The rule text is given to the note job and to the day and period summary jobs, as what to keep and what
  to leave out; the checks in code (4.3) still decide acceptance. A rule change affects notes written afterwards; notes and
  summaries already written are never rewritten. Memory writing is one *when* of a rule, so a rule is always, topic or memory-writing, never two.
  The memory-writing rules that go into a request are the first, whole, in list order, that fit beside a single exchange of the chunk in what the
  writer can take (the cells of the local second place, the remote window), counted with the writing model's tokenizer; a chunk that no longer fits
  with them is retried as single exchanges, as after a rejection, so a note is always written. A rule that does not fit, and every rule after it, is
  left out of that request and shown as the always-rules are (`memoryRulesLeftOut` in `rules_state`, "Not in use" in the Rules tab). The bound and
  the checks of 4.3 use the source alone, never the rules. The day and period summary jobs build their request the same way (`NoteWriting.build`), the rules sized beside the smallest source a summary can fall back to: one note (a part is never fewer than one, 4.3); a source that does not fit the first writer with them gives way to the notes, then to fewer notes.
- **Both paths.** Always-rules and topic rules are part of the prompt on the local and the remote path. The note and summary
  requests carry the memory-writing rules on both. When a remote LLM is configured, rule text is sent to that server, and
  `docs/privacy-policy.html` says so (checked in R01, as the recall line is in T03).
- **Wording.** The wrapper lines the app puts around injected rules are new prompt text, in `RulesBlock` only (the "one place"
  list of section 1); the user's rule text itself is user data: apart from the marker strip above and the trimming of surrounding whitespace it is not altered, shortened or reordered inside. The
  composer's structural protection of the mood instruction (it is placed last and identified by position, never by its text)
  is unchanged, so a rule cannot remove or move it.
- **Budget.** No count and no length limit: the always-rules are `rul`, the injected topic rules are part of `rec`, and both
  are bounded only by the budget and, for the per-turn side, by the wait of item 11.

### 4.14 Defaults from measurement

Item 12 is a work item (Q01) that runs after the rest is implemented, on the iPhone, per catalog model the checks load. It
measures a nearly full window against a short window and sets defaults from the evidence by a stated rule, so they can be
derived again after any change. The user's override always wins.

- **The two states, measured states and not token counts.** *Nearly full:* the conversation seeded until `h` is at the trigger
  of 4.4, just before a step. *Short:* a fresh conversation, right after Reset chat. Each measurement is repeated 3 times; the
  run-to-run spread is the range of the 3 runs.
- **The quality set.** Facts planted at depths derived from the window: three facts in each of the oldest, the middle and the
  newest third of the nearly full window (nine facts), each asked once and scored present or absent in the reply; instruction
  following: the 12-phrase core set of `look` (a tool call made when it should be and not otherwise) and twelve mood-and-persona
  prompts (the mood tag present and valid, the persona kept); generation speed and first-word delay of every turn. The same
  set, without the depths, runs on the short window.
- **The decision rule.** A window size passes when (a) every quality score is at least the short-window score minus the
  spread (the evidence records the spread of the 3 short-window runs); (b) generation speed at that window is enough for speech to stay real-time, the AU03 criterion already on main (no
  TTS underrun); (c) the first audio of a normal turn is within AU03's fixed 4,000 ms (measured first-word delays are reported, never the pass line, 4.6). The per-model default window
  is the automatic size when it passes, otherwise the largest of the successive halves of it (rounded down to
  `ContextSizing.granularity`) that passes; halving stops at the minimum context on main (256, `ContextInitParams.normalized`).
  If no size passes, the default is the size with the best quality scores and the evidence records that the model fails the
  rule; nothing is hidden. The result is written to the model's calibration entry and feeds the `automatic` argument of
  `ContextSizing.effective(userValue:automatic:trained:)`, so the existing per-model machinery is used, no new limit mechanism
  exists, and a user value still wins.
- **Auto-compact default, measured after the trigger.** At the state just before a step Auto-compact on and off are identical,
  so it is measured past it: the same seeded conversation is continued past the trigger, with a step (on) and with the fitter's
  drop of the oldest exchanges (off), and then the nine planted-fact questions are asked. The default is the setting with the
  higher planted-fact score; on when they tie. Each setting has its own seeding.
- **The wait of item 11:** the smallest wait for which every hit of the calibration set that passes the gate fits (the largest
  block size in the T05 distribution divided by the measured read speed), and not above the model's baseline first-word delay.
- **Recorded:** the evidence, the rule's inputs and the resulting defaults in `docs/ai/evidence/Q01/<model>.json` and the
  calibration file, which the Q01 lane commits; re-running Q01 re-derives them.

## 5. Work items

Order and dependencies: **T01 and T02 are done and merged.** C03, C01, T03 and T04 can be built in parallel from the
start. C03 has two parts that merge separately: **part 1 (the budget)** is `ContextBudget`, the remote window lookup, the
budget readout and `meta.tokens`; it changes what no prompt contains and merges first, because T03's recall bound and
T04's result bound are its free cells. **Part 2 (the window)** removes the fixed limits and slack, the entry cap and the
fixed tool allowance, restores by token count, and cuts the remote request; it merges together with C02, because the fixed
slack is the only thing keeping the prefix stable once the window is full and the background step that replaces it is built
in C02 (and C04). Main never carries a full-window build without the background step. T03 integrates after C03 part 1 and
T04 after both; C01 integrates when proven. C02 needs C01 and C03. C04 needs C02 and C03. T05 needs C04. T03.1 (the
checkpoint at the end of the user message) is part of T03. R01a needs only C03 part 1 and merges
after it; R01b needs T03; R01c needs C04 (and T05 for the summaries). Q01 runs last, after T05 and every other item.

Files that more than one item changes, so the lanes rebase at every merge: `Pipeline/VoicePipeline.swift` (T03, T04, C03,
C02), `LLM/LocalLlamaProvider.swift` (T03, C03, C02, C04), `LLM/LlamaContext.swift` (T03's hint, C01's probes, C02),
`LLM/LLMBackend.swift` (T03, C03), `Memory/TimelineRecorder.swift` (T04, C03), `Models/ConversationModel.swift` (T03),
`App/SettingsStore.swift` (T03, C03, C04, T05). C03 and C01 share no file except the harness commands.

Working next to the other sessions:

- Each item is built in its own lane (`../volocal-lanes/<name>`, branch `lane/<name>`); no other lane or its files are touched.
- The lane is rebased on main at the start of every item and before it integrates. Edits to shared files
  (`VoicePipeline`, `LocalLlamaProvider`, `LLMRouter`, `SettingsStore`, `control-manifest.json`) are kept small and
  local (new functions and call sites, no reformatting), and the generated manifest is regenerated after a rebase.
- Each item integrates on its own (`scripts/lane.sh integrate <name>`) as soon as it is reviewed and its checks pass on the iPhone.
- Development checks run in the lane's simulator. The iPhone is taken only through `scripts/device-lock.sh`.
- Code is adversarially reviewed against this document, scope first: every behaviour, setting, limit, policy, wait or
  check must trace to a request in section 1 or a line of this document, and a typed-in number that limits what the
  model sees fails the review. Tests and the iPhone check run once on the reviewed code.

Every item works on the local and the remote LLM path, ends with a short on-device check, and its validation scripts
run in under 10 minutes each with no thermal loops and no fixed sleeps (they wait on the harness). On-device runs use
injected text turns and `seed_history` (from T01 it writes its turns through the timeline path, so seeded messages have
rows and `seq`); scripts that cover several models run one model per invocation and record each model's pass and run
time separately.

### T01 Timeline store and the saved conversation (done)

Merged. The store, recorder, restore, Reset marker, Erase, Memory tab and privacy policy are on main
(`Memory/TimelineStore.swift`, `TimelineTypes.swift`, `TimelineRecorder.swift`, `Settings/MemorySettingsView.swift`,
`Debug/HarnessCommandsTimeline.swift`); checks `VolocalTests/TimelineStoreTests.swift` and `validation/t01.sh`; evidence
`docs/ai/evidence/T01/`. What T01 left for later items: tool rows (gaps T01.1, T04) and the restore by token budget (C03).

### T02 Search: full text, embeddings, hybrid (done)

Merged. `Memory/TimelineSearch.swift`, `MemoryEmbedder.swift`, `EmbedderModel.swift`, `Pipeline/IdleWork.swift`, the Low
Power Mode observer and the harness commands are on main; checks `validation/t02.sh` and its unit tests; evidence
`docs/ai/evidence/T02/`. What T02 left: the three fixed search numbers of 4.9 (removed in T03) and the hedge warm-up stop trigger (wired in C02, gaps T02.1).

### T03 Automatic recall

- **Files:** `Memory/RecallGate.swift` (the gap statistic and the term-kind rule of 4.10, the fitted cut read from the
  calibration file; the term-kind rule gives exact names a path on every message),
  `Memory/TimelineHub.swift` and `Memory/TimelineStore.swift` (the running vector sum `Σ` of the stored turn vectors and their count:
  added on write, subtracted on delete, dropped by Erase, rebuilt with the re-embedding), `Memory/RecallGate.swift` reading the
  calibration file `docs/ai/evidence/T03/calibration.json`, `scripts/fixtures/recall-rules.py`, `recall-rules2.py` and `recall-rules3.py`
  with `docs/ai/evidence/T03/rules-results.json`, `rules2-results.json` and `rules3-results.json` (the committed calibration
  set, the fit and its results, re-run when the embedder changes), harness `embed_dump` (the calibration set's embeddings from
  the phone),
  `Memory/RecallBlock.swift` (the
  one place of the recall wording; builds whole lines within the free cells of 4.10, no hit count, no character cut);
  changed `Memory/TimelineSearch.swift` (no candidate depth, no default limit) and `Pipeline/IdleWork.swift` (`EmbeddingJob`: every
  saved turn with text is embedded, the backlog of shorter turns is embedded in the breaks), `Models/ConversationModel.swift`
  (`recall` field, merge rule), `LLM/LLMBackend.swift` (`chatMessages` renders
  it), `LLM/LocalLlamaProvider.swift` and `LLM/LlamaContext.swift` (the checkpoint at the end of the user message, with
  its `PrefixHints` field), `Pipeline/VoicePipeline.swift` (search before the reply starts, inside the turn's task),
  `App/SettingsStore.swift` + `Settings/MemorySettingsView.swift` (on / off), harness (`recall_probe`, last recall in
  `state.timeline`). It starts from branch `t03-saved` (commit 20792ef2) rebased on main; its
  fixed hit count, token cap, line cut and per-hit halving are removed and the free cells of 4.1 bound the block. The
  free cells come from `ContextBudget` (C03), so T03 is built in parallel with C03 and integrates after it.
- **Tests (sim):** the gap after the largest drop on a fixture where a hub row has the highest plain cosine and fails while a true match
  passes; a row's hub mean excludes the row itself; the running sum equals a recomputation after writes, deletes and Erase and is rebuilt when its count does not match;
  the statistic does not exist at `N` = 0 and 1 and with all rows identical (`σ` = 0), and only the term-kind rule decides
  then; the statistic is undefined at `N` = 2 (fewer than two rows above the mean) and with fewer than two rows above the mean; a fact stated in 0, 1, 2 and 4 turns (different and identical text) is
  found by the rows above the largest drop; the behaviour at `N` = 2, 3, 5 and 24 matches the evidence; the term-kind rule accepts a multi-piece name that the row's text matches and rejects a one-piece word, with no
  cut, and prefix matching gives the same result; with the embedder not loaded recall is skipped and the turn does not wait;
  a message that passes neither rule adds nothing; when the wait passes before the recall has finished the turn goes on without recall, the recall is cancelled (checked after the embedding, per scan batch, before the term search and before the block) and its result dropped; the winner stops the timer; a cut turn cancels the recall; with no wait set or measured nothing bounds it; the committed set at the shipped cut accepts none of the unrelated queries
  at any padded `N`, and the counts of accepted positives equal the evidence file; the calibration evidence names the embedder
  id and the check fails for another; the block holds whole lines only and every
  hit the gate passes is in it while the free cells allow; a hit that does not fit is left out and a shorter one is
  tried; the result changes with the free cells; the block is in the prompt form and not in the shown text or the saved
  `text`; it stays on its message on later turns (identical prompt prefix) and through a merge and a restore; nothing
  from the live window is recalled; recall off adds nothing; the remote request body carries the block; a search ranks every
  matching row and a one-word turn gets a vector (no candidate depth, no minimum, no default limit); the gate
  decides with zero hits (no block) and with one hit; an OR-joined match over
  several weeks of seeded turns adds only the hits that pass.
- **On-device validation:** `validation/t03.sh` (serial-audio, local; estimated 6 minutes) and `validation/t03-remote.sh`
  (estimated 4 minutes), both: a name, a number and a
  preference planted, then Reset chat (they are now outside the window); asked in other words: the reply contains
  each (on both paths, asserted; the request the Mac server receives carries the block exactly as `RecallBlock` rendered it); an exact name asked alone, a real name from the committed set that the term-kind rule catches, is recalled; with recall off it does not; `embed_dump` writes the phone's embeddings of the calibration rows and queries; the cut in
  `docs/ai/evidence/T03/calibration.json` was fitted on those phone vectors (`"vectors": "phone"`), and `t03.sh` computes the set's
  decisions on the phone at the shipped cut, compares them with the committed values and records the phone-against-Mac drift;
  acceptance is that the app's code path reproduces the script's decisions, with zero unrelated queries accepted at every
  padded size `t03.sh` can build in under 10 minutes (the largest size reached is recorded; as 4.10 says, this alone is
  circular) and the count of positives accepted recorded as measured, not as a target; the per-query and per-write cost are measured on the phone; the turn after a recall turn reuses its prompt in full (the checkpoint at the
  end of the user message; gaps T03.1); first token for no-recall and recall turns against the same turns with recall
  off in the same session (the 4.6 rows, reported); the mood tag is present on recall turns.
- **How the fact is put outside the window here:** Reset chat (the compaction that would move it out does not exist
  yet). Before C04 exists the script asserts from the timeline state that no notes exist. Reset chat keeps notes, so once C04
  has landed the script sets the model's Auto-compact off and asserts that `memory_state` shows an empty memory block
  before it asks; otherwise the fact would be answered from the block. The
  proof that a fact is found after compaction is C04's and T05's (`c04-lookup.sh`, `t05-lookup.sh`).
- **Privacy check:** `docs/privacy-policy.html` says that recalled snippets are sent to a configured remote server (4.12);
  a test reads the file for that statement and `t03-remote.sh` shows the block in the remote request body.
- **Time bound (item 11):** `Memory/RecallBlock.swift` reads the "Longest wait for memory" setting (`SettingsStore` memory
  group, a control on the Memory tab) and the measured read speed, and applies the two ceilings of 4.10. Sim test: the block
  never exceeds `⌊v × w⌋` or the free cells with a fake `v`, follows a change of the setting, holds whole hits only, highest
  ranked first; with `v` unmeasured on the remote path only the free cells apply. On-device step in `t03.sh` and
  `t03-remote.sh`: the wait is set small and the recall block's measured size is at most `v × w` while a larger wait admits
  more hits; the recall turn's extra first-word delay is at most `w`.
- **Acceptance:** all of the above on the iPhone.

### T04 Memory tool

- **Files:** new `Tools/MemoryTool.swift` (the tool, its description, its result rendering within the free cells of
  4.11), changed `Pipeline/VoicePipeline.swift` (registration where `LookTool` is registered),
  `Memory/TimelineRecorder.swift` (a `tool` row for every tool result of a step, restored with its exchange; closes gaps
  T01.1), harness (`memory_tool_run`). It integrates after C03 (its result bound is the free cells from `ContextBudget`) and after T03 (search without limits).
- **Tests (sim):** schema and spec; a call returns dated whole lines; the model's `limit` and date arguments; bad
  arguments give an error result; "nothing found"; the result is not cut by the loop's default trim and fits the free
  cells; cancelling the call ends it; the spec is in `ToolRegistry.enabledSpecs()` and in the remote request body when
  tools are passed; a tool step is saved as `tool` rows and restored with its exchange, calls and results in the order
  they ran.
- **On-device validation:** `validation/t04.sh` (local; estimated 5 minutes) and `validation/t04-remote.sh` (estimated 3
  minutes): `memory_tool_run` on the phone returns the planted turn; end to end, the
  model calls the tool in its own native format and answers from its result, on the local path and the remote path
  (a planted fact outside the window, asked with automatic recall off); the tool step is a row in the timeline and is
  in the restored window after a relaunch. The fact is put outside the window by Reset chat here, with no notes asserted from the timeline state before C04 exists, and with the model's Auto-compact off and an empty memory
  block asserted before the question once C04 has landed (as for `t03.sh`); the post-compaction proof is C04's and T05's
  (`c04-lookup.sh`, `t05-lookup.sh`).
- **Time bound (item 11):** the tool's result obeys the two ceilings of 4.11. Sim test: without a `limit` the result is the
  gate-passing hits within `min(free cells, ⌊v × w⌋)`; with a model `limit` of N the result has at most N hits and still
  respects both ceilings; whole hits only. On-device step in `t04.sh` and `t04-remote.sh`: the wait is set small, the
  call's result is within it, and the model still answers from what fits.
- **Acceptance:** all of the above on the iPhone.

### C03 Budget, restore by token count, no fixed limits

Built first, in parallel with T03, T04 and C01; its tests run in the simulator. **Part 1** computes and shows the budget
and changes what no prompt contains; **part 2** replaces the fixed limits and merges together with C02, because the
fixed turn slack is the only thing keeping the prefix stable once the window is full and the steps that replace it are
built in C02 and C04. Main never carries a full-window build without the background step.

- **Files, part 1:** new `LLM/ContextBudget.swift` (the pure budget of 4.1: `H`, `h`, `free`, from measured counts),
  `LLM/LocalLlamaProvider.swift` (supplies the measured template, tool and image tokens to the budget; the prompt itself
  is untouched), `Memory/TimelineRecorder.swift` and `Models/ConversationModel.swift` (each message's token count is
  recorded in `meta.tokens` and cached on the live message, so only new text is tokenised on a turn),
  `LLM/RemoteOpenAIProvider.swift` + remote settings (the window lookup of 4.1 only: server-reported, the user's
  value, the local `n`, `ModelFit.plannedContext`), `Settings/BrainSettingsModel/View` + `App/SettingsStore.swift` (the
  read-only budget line and the remote window setting), `Debug/HarnessCommands*.swift` (`budget_state`, the same readout).
- **Files, part 2 (merges with C02):** `LLM/LLMBackend.swift` (`HistoryWindow` takes `H`; `Config` and its fixed limits
  and slack are deleted; every reference to `historyWindow`, `maxTurns`, `maxTokens` and `slackTurns` goes:
  `LocalLlamaProvider.swift` (the property, the call and its log line), `Debug/HarnessCommands.swift` and
  `Debug/HarnessCommandsLLM.swift` (the state field and the setter), the comment in `Pipeline/VoicePipeline.swift`, and
  the tests in `LocalProviderTests`, `VisionEngineTests` and `ToolLoopTests`; a grep for the four names must come back
  empty), `Pipeline/VoicePipeline.swift` (`maxHistoryEntries` and `trimEntries` deleted) with `Models/ConversationModel.swift`
  (`trimEntries`), `Memory/TimelineRecorder.swift` (`restoreWindow` by stored token counts, rows without counts counted as
  in 4.1), `LLM/LocalLlamaProvider.swift` (the fixed tool allowance of the fitter replaced by the measured tool block; the
  bounded reads and the step-form prompt of 4.4), `LLM/PromptFitter.swift` (memory field, cut order; existing persona
  handling unchanged), `LLM/RemoteOpenAIProvider.swift` (the request cut to the window per request by the same fitter).
  The entry-cap removal, the fitter allowance and the remote cut are in part 2 because each changes what a prompt or a
  remote request contains, and without the step that replaces the fixed slack the remote cut would drop the oldest
  exchange on every turn and defeat the server's prefix cache.
- **Tests (sim), part 1:** `H` for every term changing (persona, always-rules (`rul`), tools, memory, recall, reply and thinking settings,
  template); remote window lookup: server-reported, then the user's value, then the local `n`, then
  `ModelFit.plannedContext`; `meta.tokens` is written and a turn tokenises only the new text; the budget line shows the
  terms; the rendered prompts of a fixed set of conversations are byte-identical to main's (nothing changes what any
  prompt contains); the set includes a window-full conversation and a conversation with a tool step.
- **Tests (sim), part 2:** the entry cap is gone and a conversation of several hundred entries stays complete in RAM;
  restore by token counts, including rows with no `meta.tokens`; the window start under `H`, cut only by `H`; image turn
  counted and protected; fitter cut order and the measured tool allowance; the bounded read drops the fewest oldest whole
  exchanges; the step-form prompt after a lost sequence; the remote request is cut to its window per request; no
  hard-coded limit remains (a test reads the sources for the removed names and numbers).
- **On-device validation:** first token and first audio of a normal turn, of a bounded-read turn and of a lost-sequence
  turn at the loaded size are measured and reported (a time is never the pass line, 4.6). Each script is under 10 minutes:
  - `validation/c03-budget.sh` (serial-audio, local; part 1; estimated 3 minutes): `budget_state` equals the arithmetic at
    the automatic size and at one override size; `meta.tokens` is recorded; a normal turn's first token and first audio
    are measured and reported; the pass line is AU03's fixed first-audio limit.
  - `validation/c03.sh` (serial-audio, local; part 2; estimated 6 minutes): the window criteria (history equals `H`, a
    fact planted early is recalled, the vision turn, the full-window bounded read, the lost sequence's step-form prompt,
    the restore) are proved at a small user-override size, which exists on main and fills in seconds, so a check loads a
    small context and fills it quickly; only the footprint and one normal turn at the automatic size need the full
    window, read once (about 1.5 minutes at 400 tok/s). Automatic recall off; the full-window bounded read is measured on
    the new code and reported with the size of what it read, since main cannot produce that row; a normal turn with its
    prefix reused is measured and reported, and passes within AU03's fixed first-audio limit.
  - `validation/c03-remote.sh` (serial-audio, remote against the Mac server with its reported window; part 2; estimated
    4 minutes): the conversation is cut to that window per request; with the server's report removed the local `n` is
    used; the request bytes before the cut are identical from turn to turn.
- **Acceptance, part 1:** `H` as the arithmetic gives it, the budget line, the remote window lookup, `meta.tokens`,
  prompts unchanged. **Part 2:** history used equals `H`; no turn exceeds `n`; local and remote both cut by the budget.

### C01 Prove the background-build mechanism and measure the baselines

What the context-size work already measured is not repeated: the footprint of the context against `n`, the paging
behaviour, the other resident models and the automatic size (`ctx-fit-measurements.json`). What C02 and C04 still need
and nobody has measured: which mechanism of 4.4 gives a build its cells on each model class; the baselines of 4.6 at
the loaded size; the swap and trim probes. C01 is that, a proof of the engine design of 4.4 on the iPhone, not a table
over context steps. Whatever its outcome, the budget of 4.1 does not change.

- **Design:** harness commands plus the engine probe code they need (second sequence, in-place trim with a position
  shift, second context, swaps, prewarm boundary), which C02 keeps and builds on. `select_model` gains `force`;
  `ctx_probe` gains `nSeqMax`, `kvUnified`, `swaFull`. A `ctx_matrix` command runs, for one model per invocation, at the
  model's loaded size `n` (the automatic size, and for one model also one user-override size, so that the first-word
  delay is measured at every size the checks can produce):
  - mechanism 1: `seq_rm` of the covered exchanges and a position shift in place, with the memory block's new notes
    inserted, accepted or refused, per model, with the state it leaves (reply identical to a fresh prefill of the same
    prompt);
  - mechanism 2: a unified two-sequence context where the side sequence takes only the cells it uses; footprint with
    sequence 0 filled and a build of measured size running, against the single-sequence measurement of the same `n`;
  - mechanism 3: a second context on the same weights sized to a build, its memory and speed;
  - footprint at full size: the automatic `n` filled (sequence 0 at the trigger of 4.4), with a build in place on each
    mechanism that has one, against the single-sequence measurement of the same `n`;
  - the baselines on main's build: reading speed `v` with the window full; first token and first audio of a normal turn
    with reuse at a full window; of a turn after a full read; of a turn that has lost its state; checkpoint size and
    copy and restore time for the four checkpoint kinds at a full window;
  - reply speed with one sequence and with the unified buffer;
  - stop latency of one prefill chunk, alone and with STT running on an injected recording;
  - a job on the second place, then a turn on sequence 0 with unchanged reuse; the swap ways of 4.4 with the time each
    takes; `seq_rm` back to the system boundary; repeated for a vision context, with image encode time;
  - prewarm: boundary found by the two-render method on each template, and first token with and without it.
- **Scope (user decision 2026-12-25, docs/ai/gaps.md C01.2):** the keys that exist are `0-install` and the default model's (`volocal-v3-q4_k_s`: mech, `+full`, `+turns`, `+override`), listed in `validation/scope.json`; the other catalog models are measured later. The acceptance "for every catalog model" below holds for the default model until then.
- **Scripts (one model per invocation):** `validation/c01.sh <model-key>` (estimated 8 minutes: the mechanism, swap, trim and prewarm
  probes run first at a small user-override size, which exists on main and fills in seconds, because they prove criteria of
  mechanism, not of size; then the reading speed, the baselines and the stop latency at the automatic size, on the same load of the
  weights; the full-window reads are done once each, at about 1.5 minutes per full read of 36,864 tokens at 400 tok/s).
- **Harness lifts of main's limits (C01 only):** the turns the baselines measure hold the window full, so the harness lifts main's 80-entry cap on the
  live history and opens the history window to `n` while they run (`historyCapLifted: true` in the evidence). C03 part 2 deletes the cap; the
  lift goes with it. The camera stays as the user has it (default on request, projector resident); a camera-off run is an extra recorded variant.
- **Evidence:** `docs/ai/evidence/C01/` JSON per model, `Volocal/Resources/context-calibration.json` (trim accepted,
  mechanism and swap way, per model).
- **Acceptance:** every cell above is measured on the iPhone (Perf build) for every catalog model; a mechanism is
  proven for every catalog model.

### C02 Background build, idle scheduler, prewarm

Needs C01 (the mechanism) and C03 (`ContextBudget`), and merges together with C03 part 2. On the remote path nothing is
rebuilt: the request is cut to the window per request by the fitter, and the step arithmetic runs with `B` = 0 (4.4).

- **Files:** `LLM/ContextBudget.swift` (adds the step arithmetic of 4.4: `B`, `k`, the trigger, the uncovered tail),
  `LLM/LlamaContext.swift` (the mechanism C01 chose, per-sequence state, job stop flag, swap), `LLM/ContextInitParams.swift`
  + `Models/MemoryEstimator.swift` (for mechanism 3, the second context in the fit check; checkpoints are not in the fit, see 4.5 Memory warning), the system and rolling checkpoints for models that cannot trim and are not hybrid (Gemma),
  `LLM/LocalLlamaProvider.swift` (job entry point, prewarm, build-and-swap with the token-id check), changed
  `Pipeline/IdleWork.swift` (the engine jobs: prewarm, build read; the hedge warm-up stop, closing gaps T02.1),
  `Pipeline/VoicePipeline.swift` (final-exchange signal for the prewarm), `LLM/LLMRouter.swift` (exclusion with hedge
  warm-up).
- **Tests (sim):** the step arithmetic over measured inputs: the trigger, the uncovered tail, `k` (including the case `v·b ≤ e`), for several
  `v`, `b`, `e`, `free`; an engine job (a fake engine in the simulator, which has no model) stops on each trigger and
  resumes with its progress kept; prewarm waits for a final reply; the build restarts from the last matching point when
  history changes.
- **On-device validation:** `validation/c02.sh <model>` (serial-audio, one model per invocation, in two parts, `<model>` and `<model>+spoken`, each under the limit `scripts/c02-model.py --times` derives from C01's measured rates,
  windows filled at a small user-override size where the criterion is not about size), invoked three times: on Qwen3.5,
  on the plain-KV catalog model and on the thinking-mode catalog model. `validation/c02-full.sh <model>` (serial-audio, one model per invocation, in two parts that run one after the other, `+fill` and `+step`: seeding the
  automatic 36,864 window up to the trigger reads about 21,000 tokens (the depth at the trigger, from the arithmetic of 4.4), about 175 s at the measured 120 tok/s (`scripts/c02-model.py`, from `scripts/c01-times.json`), the build reads `B`, 14,000 to 17,000 tokens
  at the measured speed of a build, about 130 s, plus the swap and the timed turns; each part is under the limit `scripts/c02-model.py --times` derives) runs **one full-size step on the device**: the window is
  seeded at the automatic size, the trigger is reached, the build is made and swapped; it records `B`, `k`, the build
  time, the footprint with the build in place, and the first-word delay before, during and after the step.
  `validation/c02-remote.sh` (estimated 3 minutes):
  the remote request is cut to its window per request, the request bytes before the cut stay identical from turn to
  turn between steps (the server's prefix cache is kept), and a step is due when `free < e` with `B` = 0. Each local
  invocation checks (a build is started by a harness command `side_build`):
  - after a prewarm, `reused == promptTokens − new user tokens`;
  - **lost sequence:** after a memory warning and after a background return at a full window, the first reply's prompt is
    the step-form prompt (the measured prompt tokens equal `B` plus the new message, not the whole window), no raw-window
    rebuild job runs, the turn after it reads only its new message and the history in use regrows by turns; with
    Auto-compact off the first turn takes the fitter's cut, as on main;
  - a turn injected during the build's prefill and during its decode, sequence 0 is reused in full, and the job later
    finishes from its saved progress;
  - a prompt built in the background and swapped is reused in full by the next turn;
  - the user speaks during a build: the job is stopped by the speech with its progress kept, the job goes on in the next break and the swapped prompt equals the
    canonical render (a confirmed barge-in stops a job only while a reply is playing, and a job runs only in a break, which overlaps a reply's playback only at its
    tail: that coincidence is the sim test's (`BackgroundJobTests`, the barge-in trigger), not a phone check's);
  - memory warning mid-job and mid-conversation; background and return: next turn answers and stays in the window;
  - TTS underruns no higher than AU03; first token and first audio are reported and a spoken turn's first audio is within AU03's fixed limit (4.6).
- **Acceptance:** all of the above.

### C04 Auto-compaction

Needs C02 (the background build) and C03 (the budget). On the remote path the memory block and the notes apply as on
the local path, with the step due when `free < e` (4.4); the note request goes to the remote model with the local fallback.

- **Files:** new `Memory/MemoryBlock.swift` (the one place of the memory-block wording; notes, summaries and facts read
  from the timeline store, rendered whole), changed `LLM/ContextAssembler.swift` (the memory block joins the system
  block; a note and the turns it covers never together), new `LLM/CompactionJob.swift` (prompt, parsing, checks; notes
  and facts saved to the store; the chunk `c`), `Memory/TimelineSearch.swift` + the embedding job (notes and facts
  indexed for full text and embedded; recall and the tool exclude the notes, summaries and facts the memory block is
  showing and the raw turns inside the `first_seq..last_seq` of the notes shown, 4.9), `Persona/PromptComposer.swift` (the memory block before the mood instruction; existing text unchanged),
  `Pipeline/VoicePipeline.swift`, `LLM/LLMRouter.swift` / `LLM/RemoteOpenAIProvider.swift` (memory block and note
  requests on the remote path), `App/SettingsStore.swift` + Brain settings (Auto-compact), harness commands
  (`memory_state`, `compact_now`).
- **Tests (sim):** assembler never shows a note with the turns it covers; a compaction step waits for the notes of the
  turns it moves out (or moves them out without when Auto-compact is off); parser and every rejection rule, including
  "output shorter than source"; chunks cut at exchange boundaries to `c`; image and tool exchanges in the job input;
  notes and facts survive a restart and Reset chat; remote note request and its local fallback; a note is found by
  search; nothing the memory block shows is recalled, and neither are the raw turns a shown note covers; when a note is
  cut from the block by the 4.2 order, its entry and its raw turns are found again; with no memory the prompt is
  byte-identical to main's.
- **On-device validation:** four scripts, each under 10 minutes, one model per invocation for the local ones:
  - `validation/c04.sh <model>` (serial-audio; estimated 8 minutes; for every catalog model at its loaded size, the
    seeded history built once and reused; automatic recall off so only the memory block can supply an old fact):
    - a name, a number and a preference planted in the first exchanges; history seeded and live turns added until those
      exchanges are outside the window;
    - asked again: recalled with auto-compact on, not with it off;
    - the mood tag is produced on every reply;
    - prompt tokens never above `n`; notes completed, `c` measured per model, job time and rejections recorded;
    - turns injected right after each reply (short breaks): notes still complete across breaks;
    - turns injected back to back: the conversation stays inside the window and the targets;
    - first token and first audio per turn reported, first audio within AU03's fixed limit (pass criterion), including turns that interrupt a job;
    - Auto-compact on/off in Settings changes behaviour as described;
    - after a relaunch the notes and facts are in the first prompt and the planted items are still recalled;
    - raw turn and note counts are unchanged by the steps (raw turns are never deleted).
  - `validation/c04-lookup.sh <model>` (serial-audio; estimated 9 minutes, two loads): **lookup after compaction.** At a small
    user-override `n` (which exists on main and fills in seconds) the window is filled and a step is forced with the
    harness command `compact_now`, which starts a step now and waits for the notes the step needs; a fact said only
    in a moved-out exchange is asked about three ways: (i) recall on: the reply uses the fact and the prompt contains it
    once, defined as: the fact text appears in the memory block (its note and its fact line count as that one block) and in no
    recall block and in no raw turn, asserted by counting occurrences per block in the rendered prompt; (ii) recall off, tool on: the model calls `search_memory` in
    its own native format and the reply uses the fact; (iii) the memory block cut so that the note is dropped by the 4.2
    order. The fact is planted in the first exchange, so its note is the oldest and its fact line the oldest fact. The
    note job also writes the fact line, and facts are cut after all notes (4.2), so `n` must cut both: from `memory_state`
    (the measured block, each note's and each fact line's size) the harness sets the override `n` to `sys + rul + tools + T +
    (mem − every note − the fact line holding the fact) + the newest exchange + R`. The override is accepted by
    `ContextInitParams.normalized` (minimum 256, no rounding) but llama pads the context to a multiple of 256
    (`ContextSizing.granularity`), so the harness rounds the computed value down to a multiple of 256, reads back
    `contextTokens`, recomputes from the loaded value and asserts through `memory_state` that the block contains neither
    the note nor the fact line before the question is asked. Changing `n` reloads the model (1.5 to 2.1 s measured),
    which is the second load. The fact comes from the raw turn by recall, appears once in the prompt, in the recall block.
  - `validation/c04-remote.sh` (estimated 5 minutes): the compaction criteria above on the remote path with the window
    the Mac server reports; the note request goes to the remote model with the local fallback.
  - `validation/c04-lookup-remote.sh` (estimated 5 minutes): the same three-way lookup on the remote path.
- **Acceptance:** all of the above on the iPhone, including the three lookups, local and remote.

### T05 Scheduled compaction: day and period summaries

- **Files:** new `Memory/RollupPlanner.swift` (which spans are due, raw or notes as input, cutting into parts at `c`),
  `Memory/RollupJob.swift` (uses the `CompactionJob` prompt, checks and writer); changed `Memory/MemoryBlock.swift`
  (highest finished level per stretch), `Pipeline/IdleWork.swift` (job order 4.5), `Settings/MemorySettingsView.swift` +
  `App/SettingsStore.swift` (period), `Memory/TimelineSearch.swift` (summaries indexed and embedded), harness
  (`rollup_state`, clock override; `timeline_seed` also takes notes and facts).
- **Tests (sim):** exclusion: recall and the tool leave out every entry (raw turn, note or lower-level summary) whose
  span lies inside the span of a summary the block shows, and find them again when that summary is cut from the block;
  the recall fit re-run on the five-week seed records the cut and the block-size distribution
  (`docs/ai/evidence/T05/calibration.json`); planner: a finished day with notes is due, the current day is not; early fold when notes would leave
  the next exchange without room and a later summary for the rest of that day; period boundaries for 2 weeks and 1
  month from the first turn; catch-up order after an absence; raw input when it fits `c`, notes otherwise; **the input of
  a job never contains a level 2 or 3 summary**; parts cut at note boundaries cover the span exactly once; a summary is
  written once and never rewritten; a day or period summary, or a note, whose span reaches into the verbatim turns is
  not shown and the part before the cut is shown from the entries that end before it; raw turns and notes are
  untouched; the memory block shows each stretch once at its highest level; changing the period affects only periods
  not yet summarised; summaries are written with auto-compact off.
- **On-device validation:** one model per invocation for the local scripts, each under 10 minutes:
  - `validation/t05.sh <model>` (serial-audio; estimated 8 minutes) for each catalog model. The seed is five weeks on a
    moved clock: ten days with three exchanges each, one further day of real size (enough notes to exceed the measured
    capacity `c`, so the cut into consecutive parts runs on the phone), their notes, facts and vectors seeded, a name, a number and a plan
    planted in week 1, and one seeded day left without notes so that one real note job, one day job and the period jobs
    all run on the phone. The app runs injected turns with short breaks until `rollup_state` reports nothing due:
    - a day summary for every finished day and period summaries covering both finished 2-week periods, each shorter than
      its source, passing the checks, each citing its span;
    - raw turn and note counts unchanged;
    - with automatic recall off, the week-1 items are answered from the memory block;
    - turns during roll-up jobs meet the interrupt target.
  - `validation/t05-lookup.sh <model>` (serial-audio; estimated 7 minutes): **lookup after a day summary and after a
    period summary.** The seed of the first script is reused. For a fact covered only by a day summary, and again for a
    fact covered only by a period summary (the finer entries cut from the block by the 4.2 order, or the window made too
    small by a harness override of `n`, computed and rounded to a multiple of 256 as in `c04-lookup.sh`, with `memory_state` asserting that the block does
    not contain the fact before the question): with recall on the reply uses the fact and the prompt contains it once (the fact text in the memory block and in no
    recall block and no raw turn, as in `c04-lookup.sh`); with
    recall off and the tool on the model calls `search_memory` and the reply uses the fact; with the summary itself cut
    from the block, the raw turn is found by recall.
  - `validation/t05-remote.sh` (estimated 5 minutes): the remote model writes the notes and the day and period summaries
    for the same seed; each summary is shorter than its source, passes the same checks (whole sentences, every number
    present in the source, no template tokens), cites its span, is written once; a failed remote request falls back to the
    local model and the summary is still written; raw turn and note counts unchanged; the memory block shows each stretch
    once at its highest level.
  - `validation/t05-lookup-remote.sh` (estimated 5 minutes): the lookup scenario of `t05-lookup.sh` on the remote path.
- **Acceptance:** all of the above on the iPhone.

### R01 Custom rules

Split so the independent part merges early. Dependencies: **R01a (always-rules)** needs only C03 part 1's budget term and merges
after it; **R01b (topic rules)** needs T03's gate and ceilings; **R01c (memory-writing rules)** needs C04 for the note job and T05
for the summaries. R01b and R01c are parts of R01, not deferrals: R01 stays open until both have merged.

- **Files:** new `Persona/RuleStore.swift`, `Persona/RulesBlock.swift` (the wrapper wording, one place),
  `Settings/RuleListView.swift`, `Settings/RuleEditorView.swift`, `Settings/SettingsTab.swift` + `SettingsRootView.swift` (the
  Rules entry); changed `Persona/PromptComposer.swift` (always-rules after the persona, no frozen byte moves),
  `LLM/ContextBudget.swift` (`rul`, and the topic rules inside `rec`), `Models/ConversationModel.swift` + `LLM/LLMBackend.swift`
  (the topic-rules carrier, with the recall carrier), `Memory/TimelineSearch.swift` (topic phrases as rows of their own kind,
  never returned by recall or the tool), `LLM/CompactionJob.swift` (the memory-writing rules in the job prompt),
  `Pipeline/VoicePipeline.swift`, `LLM/RemoteOpenAIProvider.swift`, `docs/privacy-policy.html`, harness (`rules_state`).
- **Tests (sim):** R01a: with no rules the rendered prompts are byte-identical to main's; an always-rule passes the marker strip (a `[mood:` marker in it is removed, the rest is kept as written), is outside
  `personaTokenLimit`, and appears after the
  persona and before the memory block and the mood instruction, and the mood instruction's bytes and position are unchanged;
  `rul` is measured and subtracted from `H`; the rule text is kept as written; rules persist and survive Reset chat and Erase
  memory; reorder, edit, delete, off. R01b: a topic rule is injected for a message that passes the gate and absent for an
  off-topic one and when switched off; topic phrases never come back from recall or the tool; a topic rule still fires after Erase memory (the index is rebuilt) and after an embedder change; a topic rule is injected once per window and again after its message left it; topic rules and the recall block
  share the two ceilings, rules first, whole only; the carrier survives merge and restore. R01c: the rule text is in the note
  job prompt and in the day and period job prompts, and not in the prompt of a normal turn.
- **On-device validation:** `validation/r01a.sh` (local; estimated 5 minutes) and `validation/r01a-remote.sh` (estimated 4):
  an always-rule (a distinctive instruction) is followed on every turn, is absent when off, and the mood tag is present on
  every reply; the privacy policy states that rule text is sent to a configured remote server. After T03:
  `validation/r01-topic.sh` (estimated 5) and `validation/r01-topic-remote.sh` (estimated 4): a topic rule is followed on the
  turn about its topic, absent on an off-topic turn and when switched off. After C04 (and T05 for summaries):
  `validation/r01-memory.sh <model>` (estimated 6) and `validation/r01-memory-remote.sh` (estimated 4): the rule text is in the
  note job's prompt and the note keeps what the rule asks for and leaves out what it excludes, with the checks of 4.3 still
  passing.
- **Acceptance:** all of the above on the iPhone.

### Q01 Defaults from measurement

Runs after T05 and every item before it, because the defaults depend on the finished system. Design: 4.14.

- **Files:** harness commands (`quality_probe`: the fixed question set, planting at depths, scoring), the calibration file
  `Volocal/Resources/context-calibration.json` (per-model default window, Auto-compact default, the wait), the setting
  defaults in `App/SettingsStore.swift`, evidence `docs/ai/evidence/Q01/`.
- **Tests (sim):** the decision rule on fake measurements: the automatic size passes; one fails on quality, on speed or on
  delay and the half is chosen; the largest passing half; the user's override wins; the Auto-compact tie goes to on; the wait
  rule; the quality scorer on canned replies (mood tag valid, tool call made and not made, persona kept, planted fact present).
- **On-device validation:** one model per invocation, each under 10 minutes, no thermal loops, each measurement with its own
  seeding: `validation/q01-short.sh <model> <run>` (fresh conversation, one run of the quality set; estimated 3 minutes, invoked
  3 times); `validation/q01-full.sh <model> <run>` (the window seeded to the trigger, about 1.2 minutes at 400 tok/s for about
  28,000 tokens, then one run of the quality set and the speed and delay measurements; the script re-seeds to the trigger state before each
  run and holds it during the quality set with that model's Auto-compact off for the measurement, recording any step that
  fires; estimated 5 minutes, invoked 3 times);
  `validation/q01-compact.sh <model> <on|off>` (the seeding, the continuation past the trigger with a step or with the fitter's
  drop, then the nine fact questions; estimated 6 minutes, invoked twice). A model that fails the rule at the automatic size is
  measured again at the next half with the same scripts and a size argument.
- **Acceptance:** for every catalog model the evidence file holds both measurements, the rule's inputs and the derived
  defaults; the defaults are in the calibration file and take effect with no user value set; a user value still wins.

### Coverage of the request

| Request (section 1) | Design | Item | Acceptance criterion | Script |
|---|---|---|---|---|
| 1 History window scales with the context | 4.1 | C03 parts 1 and 2 | history used equals `H`, complete in RAM up to `H`, no turn above `n` | `c03.sh`, `c03-remote.sh` |
| 2 First-word delay measured at every size; room from real numbers | 4.6, 4.1, 4.10 | C01, then C02 to C04 | delay measured at the automatic size of each model and one override size; recall and tool bounds are the free cells | `c01.sh`, rows in `c02.sh`, `c03.sh`, `c04.sh` |
| 3 Automatic compaction, configurable, per model | 4.3, 4.7 | C04 | Auto-compact on/off changes behaviour; notes complete | `c04.sh` |
| 4 Carry as much context as possible | 4.4 | C02, C03 part 2 | history in use reaches the trigger of 4.4, not less; steps at the trigger | `c02.sh`, `c02-full.sh`, sim arithmetic tests |
| 5 Background, at every break, inside the window | 4.4, 4.5 | C02, C04 | interrupt target met; sequence 0 reused in full; swapped prompt reused | `c02.sh`, `c02-full.sh`, `c02-remote.sh`, `c04.sh` |
| 6 Saved permanently, one timeline, by id | 4.8 | T01 (done) | rows survive relaunch; window restored | `t01.sh` |
| 7 Scheduled compaction, two weeks or a month | 4.3 | T05 | day and period summaries written once, within checks | `t05.sh`, `t05-remote.sh` |
| 8 Search by full text and embeddings; memory tool | 4.9, 4.11 | T02 (done), T03, T04 | paraphrase and exact-name finds; the model calls the tool and answers from it | `t02.sh`, `t04.sh`, `t04-remote.sh` |
| 9 Rev 5 still applies: budget, rolling window, summarising in the background | 4.1, 4.3, 4.4 | C03, C02, C04 | as items 1, 4 and 5 | as above |
| 10 No hard-coded limits | whole document | C03 part 2, T03 | the source grep finds none of the removed names; search has no depth, minimum or default limit | sim tests of C03 and T03 |
| Agreed: automatic recall besides the tool | 4.10 | T03 | planted facts recalled after Reset chat; none with recall off | `t03.sh`, `t03-remote.sh` |
| Agreed: raw turns never deleted | 4.2, 4.8 | C04, T05 | raw turn and note counts unchanged by compaction | `c04.sh`, `t05.sh` |
| Agreed: Reset clears the live window only; Erase memory wipes the timeline | 4.8 | T01 (done) | rows remain after Reset; tables empty after Erase | `t01.sh` |
| Agreed: pictures saved as the text of the exchange | 4.8, 4.3 | T01 (done), C04 | no pixels stored; an image exchange enters a note as text | `t01.sh`, sim tests of C04 |
| Agreed: privacy policy rewritten | 4.12 | T01, T02, T03 | the policy states local storage, backup, erase, the embedding download and snippets sent to a remote server | policy test, `t03-remote.sh` |
| 11 Time bound on what is read before the reply | 4.10, 4.11, 4.7 | T03, T04 | recall block and tool result within `min(free cells, v × wait)`, whole hits, highest ranked first | `t03.sh`, `t04.sh` and the remote ones |
| 12 Quality and speed with a nearly full window; defaults from evidence | 4.14 | Q01 | derived defaults recorded; the user's override wins | `q01-short.sh`, `q01-full.sh`, `q01-compact.sh` |
| 13 Custom rules injected at the right times | 4.13 | R01a, R01b, R01c | followed on the turn it applies to, absent when off or off-topic, present in the note job prompt; local and remote | `r01a.sh`, `r01-topic.sh`, `r01-memory.sh` and the remote ones |
| Lookup after compaction | 4.2, 4.9 to 4.11 | C04, T05 | the three-way lookup after a step, a day summary and a period summary, local and remote; the prompt holds the fact once | `c04-lookup.sh`, `c04-lookup-remote.sh`, `t05-lookup.sh`, `t05-lookup-remote.sh` |

## 6. Risks

- **Note quality on models under 4B** has no published evidence. The planted-fact check per catalog model is the gate,
  and prompt, chunk size and checks are tuned per model until it passes.
- **A background build needs cells** while it runs. With shared cells the old prompt and the build are resident together,
  so a step is due before the window is full (4.4). Two sequences on one context on Metal with hybrid models is
  unproven here, and a shared buffer may slow replies. C01 measures the three mechanisms per model and picks the first
  that works; the budget formula does not change with the outcome.
- **Heat and battery:** once the window is full, the builds of 4.4 use the measured break time of the conversation.
  They pause in Low Power Mode and under heat, and the bounded read keeps every turn inside `n` meanwhile (a turn on it
  reads more than a normal turn; its time is reported, not limited); C04
  records thermal state over its run.
- **Memory:** a second context (mechanism 3) can lower the automatic size of a heavy-KV
  model; the fit check and badge show that. Checkpoints are not part of the automatic size: a memory warning frees by the
  design point (4.5).
- **Embedding model next to the chat model:** if it does not fit beside a heavy-KV chat model, the fit check shows it
  and search runs on full text for that model.
- **Recall precision:** a wrong snippet can mislead a small model. The gate's cut is measured in T03, with its limits stated in 4.10, and the block
  is framed as possibly irrelevant to the model.
- **Tool calling on small local models** is unreliable; automatic recall is the base and the tool an addition.
- **Shared files with the other sessions:** rebases can conflict; edits there are kept small and the lane rebases at
  every item.

## 7. Decisions worth a look in review

1. The history window is all of `n`. On the rebuild path (shared-cell build) the history in use grows to
   `H − B − 2·k·e` before a step (`H − k·e` with a second context, `H − e` in place and on the remote path), and with the
   in-place path raw history stays at about `H`.
2. Which turns leave at a step: a step keeps as much raw history as the mechanism can keep without paying a rebuild for
   it. In place, only the fewest oldest exchanges leave. On the rebuild path (a shared-cell build, a second context, a remote
   request whose prefix changes) every covered exchange leaves, because a minimal move there would hold raw history near
   `H/2` and rebuild about that much every few exchanges (45 s of reading against breaks of `v·b` = 3,200 tokens per
   exchange), while the full move carries somewhat less raw history on average (about 14,500 tokens against about 18,000 in the
   example) for one rebuild of `B` (17 s) per window instead of one every few exchanges, the trade made against item 4; a covered exchange stays in the prompt as its note (item 4 of section 1). The default Volocal v3 is hybrid and
   on the build path unless C01 proves otherwise. Without notes the physical bound of a shared-cell build applies (4.4).
3. `e` is the mean size of the exchanges in the window, not the last exchange, so one long or short exchange does not
   move the trigger. The factor 2 in `free < B + 2·k·e` is the landing exchanges counted once in the live sequence and
   once in the build's catch-up (4.4).
4. Notes, verbatim facts and write-once summaries instead of a single rolling summary.
5. The answering model writes the notes and summaries (local or remote); no second chat model is loaded. The only
   other model is the 37 MB embedding model on the CPU.
6. Each model's context size is its own (automatic or the user's value); the reply and thinking reserves are the user's
   settings.
7. Remote has a window of its own: what the server reports, or the user's entry, or the local model's `n` (the remote path always has the local fallback, so the conversation must fit it anyway).
8. Every turn is saved on the phone in one never-ending timeline (SQLite, included in the device backup); raw turns
   are never deleted by compaction.
9. Reset chat empties the live window only; memory (facts, notes, summaries) stays and "Erase memory" in Settings
   wipes everything.
10. Scheduled compaction is layered: notes at every break, a summary per finished day, a summary per finished period
    (default two weeks; one month selectable). Each is written once, from the raw turns when they fit the job and
    otherwise from the notes; never from another day or period summary.
11. Search is full text and embeddings fused; the embedding model is a separate 37 MB download and search works on
    full text without it.
12. Memories reach the model two ways: automatic recall on every turn (no model decision) and the `search_memory`
    tool. Recalled snippets ride on the newest user message, not the system block, so prompt reuse is kept.
13. An interrupted reply is saved (flagged) although it is not put back into the live window.
14. The recall gate is the gap after the largest drop on the hub-corrected cosine (hub mean over all rows) or the term-kind rule
    (4.10), chosen and fitted on a committed calibration set because a z-score of the best row fails as the timeline grows (a
    cut fitted at 92 rows accepts 54 of 69 unrelated queries at 40,000 rows), a gap to the second row collapses when a fact is
    said in several turns (facts found 18, 9, 9, 9 of 30 at 0, 1, 2, 4 restatements against 18, 20, 19, 18), and a union of a
    cosine cut and a BM25 cut could not separate the classes. The cut is a fitted number with its evidence file, re-fitted when
    the embedder id changes and in T05, not a size limit; the size of a block is bounded only by the ceilings. The held-out
    leakage and the margins are stated in 4.10; the drop is searched among the rows above the query's own mean, which gave the same numbers as a top `⌈√N⌉ + 1` width
    without a picked width (4.10).
15. `PromptComposer.personaTokenLimit` (a quarter of `n` on main) is left unchanged: it belongs to the persona feature and
    was not named in the instruction (the history window, the entry cap, the recall cap and the budget).

16. The custom-rules interpretation (item 13) is mine, for correction: a rule is text, a *when* (always, topic, memory
    writing) and an on/off; always-rules sit after the persona and before the memory block and the frozen mood instruction;
    topic rules use the recall gate against an indexed topic phrase and come before recall in the per-turn ceilings; memory
    rules go to the note and summary jobs; no count or length limit beyond the budget; rules are settings like personas.
17. The default of the wait (item 11) is not picked: it is the model's baseline first-word delay until Q01 derives it from
    the planted-fact block sizes and the baseline.
18. Q01's rule turns measurements into defaults: quality within the run-to-run spread of the short window, real-time speech
    speed (AU03), first-word delay not above the baseline; the largest passing half of the automatic size is the model's
    default window; the user's override wins. A measured per-model default with the override winning is consistent with
    request 10: it is derived from measurement and re-derivable, replaces no limit with a typed number, and the user can set
    any value up to the trained length. The Q01 lane commits the calibration file.

## 8. Sources

- llama.cpp: `tools/server/server-context.cpp` (context shift, checkpoints), `llama.h` state and sequence API; issues
  [20225](https://github.com/ggml-org/llama.cpp/issues/20225), [21831](https://github.com/ggml-org/llama.cpp/issues/21831);
  [prefix caching write-up](https://vadim.blog/understanding-prefix-caching/)
- PocketPal: `src/hooks/useChatSession.ts`, `src/utils/bannerVariantResolver.ts`, `IncreaseContextSheet.tsx` (local clone)
- Apple [TN3193](https://developer.apple.com/documentation/technotes/tn3193-managing-the-on-device-foundation-model-s-context-window)
- aider [`history.py`](https://github.com/Aider-AI/aider/blob/main/aider/history.py); opencode
  [`compaction.ts`](https://github.com/sst/opencode/blob/dev/packages/core/src/session/compaction.ts); Codex
  [`compact.rs`](https://github.com/openai/codex/blob/main/codex-rs/core/src/compact.rs);
  [Anthropic compaction docs](https://platform.claude.com/docs/en/build-with-claude/compaction); Cline SDK context extension
- Pipecat [context summarization](https://docs.pipecat.ai/server/utilities/context-summarization); LiveKit
  `chat_context.py`; OpenAI Realtime [cookbook](https://developers.openai.com/cookbook/examples/context_summarization_with_realtime_api)
  and [truncation docs](https://developers.openai.com/api/docs/guides/realtime-costs)
- LangChain `ConversationSummaryBufferMemory`; LangMem `SummarizationNode`; Letta summariser prompts;
  [MemGPT](https://arxiv.org/abs/2310.08560); [mem0](https://arxiv.org/abs/2504.19413);
  [Mastra observational memory](https://mastra.ai/research/observational-memory);
  [recursive summarisation](https://arxiv.org/abs/2308.15022); [sleep-time compute](https://arxiv.org/abs/2504.13171);
  [LongMemEval](https://arxiv.org/abs/2410.10813)
- SQLite [FTS5](https://www.sqlite.org/fts5.html); [bge-small-en-v1.5](https://huggingface.co/BAAI/bge-small-en-v1.5);
  reciprocal rank fusion (Cormack et al. 2009); llama.cpp `examples/embedding`
- Drift report on a small local model: [ryanhossain9797/bot#252](https://github.com/ryanhossain9797/bot/issues/252)
