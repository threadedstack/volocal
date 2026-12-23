# Context window, background compaction, saved timeline and memory search: spec and plan

Status: **rev 6** (2026-12-23). Rev 5 (context budget, background compaction) passed adversarial review and was
accepted by the user, who then asked for a saved, never-ending timeline with periodic compaction and memory search
(items 6 to 9 below). The items are tracks **T** and **C** in `docs/ai/plan.md`; the decisions are in
`docs/ai/initial-spec.md`.

## 1. What was asked

1. The history window scales with the chosen context size.
2. First-word delay is tested and measured at every context step; the room for summaries and memories comes from real numbers.
3. Automatic compaction, configurable in Settings and dependent on the model in use.
4. The context window is tuned to carry as much context as possible.
5. Compaction runs in the background, at every break, without affecting use of the app and without leaving the context window.
6. The conversation is saved permanently on the phone: one timeline that never ends, every turn stored by id.
7. The timeline is compacted over time on a schedule (every two weeks or every month), as a history that is kept.
8. Past conversations can be searched by full text and embeddings together. A memory tool, offered to the model through
   the tool-calling layer, lets it look up facts it does not have.
9. Everything from rev 5 that still applies stays: the budget, the rolling window, summarising in the background.

Agreed in the discussion that followed: the tool is not the only way memories reach the model (the app also searches
on every turn and adds the best hits itself); raw turns are never deleted and summaries are layers on top of them;
Reset chat clears the live window only and a separate "Erase memory" wipes the timeline; pictures are saved as the
text of the exchange; the privacy policy is rewritten; the memory tool's end-to-end path depends on the tool-calling
work of the other session.

## 2. Where the app is today (measured or read from the code)

| Fact | Value | Source |
|---|---|---|
| Context size | automatic per model (trained length or what fits), user override per model | `ContextSizing.swift`, `ContextInitParams.swift` |
| History the local model sees | last 6 turns or 600 tokens, fixed at every step | `LLMBackend.swift:51` |
| History kept in RAM | 80 entries, oldest dropped | `VoicePipeline.swift:67,943` |
| History the remote model sees | everything in RAM, no token bound | `RemoteOpenAIProvider.swift:148` |
| System prompt | about 190 tokens (persona about 45 + mood instruction 146) | `M03/README.md`, derived |
| Persona limit | 25% of the context size | `PromptComposer` |
| Reply reserve | 160 tokens (voice default); think budget 512 when thinking is on | `SamplingParams` |
| Memory ceiling (entitled build) | 4096 MB; app + STT + TTS about 240 MB; 410 MB after 5 turns | `D05-memory-*.json` |
| Prompt reading speed | Qwen3.5 2B 327 to 417 tok/s; Gemma 3 1B 769; Llama 3.2 1B 891; LFM2.5 907 | `A05-ctx-*.json` |
| Reply speed, Qwen3.5 2B | 15 to 18 tok/s (3.5 while TTS is synthesising) | `A05/review`, `SpeechPriority.swift` |
| First token with reuse, 10-turn runs of 82 to 300 prompt tokens | 100 to 345 ms | `A07-parity-*.json` |
| First token after a window cut (600-token window) | 525 to 735 ms cool, up to 1498 ms hot | `A07-conv-*.json` |
| First audio, short reply | 794 to 1356 ms | `AU03` runs |
| Reuse mechanism | Qwen3.5 / LFM2.5: state checkpoints (about 20 MB each + 12 KB per token on Qwen3.5), copy 120 to 280 ms, taken during the next turn. Others: kept KV prefix | `LlamaContext.swift:672-718` |
| Abort latency | about 10 ms between chunks; one 128-token chunk is up to 385 ms | `A01/README.md` |
| Background | model and checkpoints are freed; reload 1.5 to 2.1 s | `D05-log-excerpt.txt` |
| Saved conversation | none: history is an array in RAM, `ConversationMessage` is not Codable, no database in the repo | `ConversationModel.swift`, `VoicePipeline.swift:67` |
| Tools in a turn | contract and remote adapter are on main; no tool loop, nothing registered, local model ignores tools (V04a, V04d in progress in another session) | `ToolTypes.swift`, `VoicePipeline.swift:716` |
| KV memory per 1024 tokens | Qwen3.5 12 MB; LFM2.5 16; Gemma 3 1B 26; Llama 3.2 1B 32; Qwen3 1.7B and Llama 3.2 3B 112 | estimator formula |

Not measured yet (C01 measures all of it): anything at a full window, anything per context step, first-word delay with
the current 190-token system prompt, reply speed of the non-default models, a second sequence on the same context.

What follows from these numbers:

- **Reading a full window is slow.** At 400 tok/s a full 2048 prompt takes about 4.6 s and a full 4096 prompt about
  9.8 s on Qwen3.5. A bigger window is only usable if the user never waits for a full read.
- **With reuse, a normal turn reads only what is new.** This is shown for short prompts only; that it holds at a full
  window (checkpoint restore grows with prompt size) is an extrapolation until C01.
- So the design has two rules: the prompt changes only in the background, and a turn never reads more than a bounded
  number of tokens.

## 3. What others do (research summary)

- **PocketPal** has none of this: it resends the whole chat, shows a banner at 80% and at full, and offers "new chat" or
  a larger context after a memory-fit check. Borrowed here: the context ladder capped at the model's trained length
  with a fit check per step.
- **llama.cpp context shift** is off by default, cuts mid-message, and is unavailable on hybrid models (Qwen3.5, LFM2),
  Gemma's sliding-window attention and multimodal contexts. Not used.
- **Apple Foundation Models** (4096-token sessions): on overflow, start a new session from a summary or selected
  entries. LiteRT-LM refuses; Ollama drops oldest whole messages.
- **Background compaction** exists in aider (summary computed on a thread from a snapshot), opencode (summary
  precomputed well before the ceiling and held), the Anthropic API docs, Pipecat and the OpenAI Realtime cookbook
  (separate task, one at a time, spliced so new turns survive, newest turns kept verbatim).
- **Numbers seen:** trigger at 60 to 90% of the window; keep the newest 2 to 4 turns or 30 to 50% of the budget
  verbatim; summary budgets of 100 to 300 words (Letta), 256 tokens (LangMem), 1/16 of the window (aider).
- **Prefix caching:** changing the start of the prompt invalidates the cache, so change it rarely and in large steps
  (OpenAI Realtime `retention_ratio`).
- **Small models:** the documented failure is losing names, titles and numbers, and a summary that is rewritten again
  and again drifts (one report: a user id became a "phone number" after 14 rewrites). Recurring fixes: append short
  segments instead of rewriting, keep facts as separate verbatim lines (mem0, Mastra), short example-led prompts
  (LangChain, Letta's 100-word prompt), validate the output and keep the old state on failure. No study covers models
  under 4B, so quality is checked on the phone.
- **iOS:** no GPU work in the background, so all of this runs only while the app is in the foreground.
- **Long-term memory systems** (MemGPT/Letta, mem0, LongMemEval, Mastra): keep the raw log and search it; summaries
  are an index over it, not a replacement. Hybrid search (BM25 for exact names and numbers, embeddings for paraphrase)
  fused by reciprocal rank beats either alone. Returning a hit with its neighbouring turns and its date matters more
  than the ranking details. Small models both over-call and under-call a memory tool, and a tool round trip costs a
  second model pass (estimated 3 to 6 s here), so retrieval that needs no model decision is the base and the tool is
  for deliberate lookups.
- **Storage on iOS:** the system SQLite has FTS5; at tens of thousands of rows a plain scan over stored vectors is
  fast enough, so no vector database is needed. A 37 MB embedding model (bge-small-en-v1.5, 384 dimensions) runs
  through llama.cpp on the CPU.

Sources are in section 8.

## 4. Design

### 4.1 One budget for the whole prompt

A pure `ContextBudget` computes, for the active model and context size `W`:

```
conversation C = W − reply reserve 160 − think reserve (min(512, W/4), only when thinking is on)
                   − system prompt (persona + mood instruction + the tool block when tools are offered,
                     counted with the model's tokenizer)
                   − margin 32 (template tokens, mood prefill)
memory room   M = clamp(share × C, 96, 1024), share default 20%, never above C/3
recent turns  H = C − tokens actually used by the memory block
```

| Context | Persona | Conversation C | Memory room M | Recent turns H (min) | Today |
|---|---|---|---|---|---|
| 1024 | default (190-token system prompt) | 642 | 128 | 514 | 600 nominal |
| 2048 | default | 1666 | 333 | 1333 | 600 |
| 4096 | default | 3714 | 743 | 2971 | 600 |
| 8192 | default | 7810 | 1024 | 6786 | not offered |
| 1024 | maximum (25% = 256) | 430 | 96 | 334 | |
| 2048 | maximum (512) | 1198 | 240 | 958 | |
| 4096 | maximum (1024) | 2734 | 547 | 2187 | |
| 8192 | maximum (2048) | 5806 | 1024 | 4782 | |
| 1024 | default, thinking on | 386 | 96 | 290 | |
| 2048 | default, thinking on | 1154 | 231 | 923 | |

The table is without a tool block; C03 re-derives it with the tools that are on main at that point.

- Memory room is a ceiling, not a reservation: tokens the memory block does not use go to recent turns. The M column
  is the answer to "how much room": 128 / 333 / 743 / 1024 tokens at the four steps with the default persona, adjustable
  in Settings (4.7). C01 confirms or corrects the table from device token counts.
- The tool block is whatever the model family's native format puts in the prompt for the enabled tools
  (`search_memory`, and the V04 tools once they are on main); on the remote path the `tools` array is counted at 3
  characters per token. The set of enabled tools changes only through Settings, never during a conversation; a
  change is treated like a persona change (the system block is rebuilt in the next break).
- Image turns count with their real image tokens (the existing `imageCosts`), and the rule that the newest image turn
  is never cut (`protectFrom`) stays.
- The fixed 6-turn / 600-token window is removed. `HistoryWindow` keeps its whole-turn logic and takes its limit from
  the budget.
- **The 80-entry cap is removed.** A message leaves RAM once it is outside the window; it stays in the timeline
  (4.8). Notes refer to turns by their timeline id, never by index.
- **Recalled snippets** (4.10) count against the memory room: what the memory block and the recall block of the
  newest message use together never exceeds M.
- **An 8192 step is added**, capped at the model's trained length, with the fit check. The memory-pressure cap steps
  8192 → 4096 → 2048 → 1024 as today's does. Continuous vision keeps its `max(chosen, 4096)` rule.
- **Remote path:** bounded by the same budget with its own window `W_remote`: detected from the server where it reports
  one (llama.cpp `/props`, Ollama `/api/show`, LM Studio model info), otherwise a per-endpoint setting with default
  8192 (choices 4096 / 8192 / 16384 / 32768). Tokens are counted with the local tokenizer when a model is loaded,
  otherwise estimated at 3 characters per token.

### 4.2 Memory (what compaction produces)

Everything below is saved in the timeline store (4.8) and survives restarts and Reset chat. Raw turns are never
changed or deleted by compaction; each layer is written once from its sources and keeps the ids of the turns it covers.

- **Notes (level 1):** append-only. Each note is one or two sentences covering a specific run of whole exchanges.
- **Facts:** short verbatim lines (names, numbers, preferences, plans), each with its source turn and date. Code
  de-duplicates them; they are never rewritten by the model. Facts may use up to half of M in the prompt; beyond that
  the oldest are left out of the prompt (they stay stored and searchable).
- **Day summaries (level 2)** and **period summaries (level 3)**: the scheduled compaction of 4.3.
- The memory block of a prompt is built from these by one rule: facts first, then the summaries that cover the time
  before the first verbatim turn, each stretch of time shown at its highest finished level (period, else day, else
  note), newest first until M is used, printed oldest first with dates. What does not fit is left out of the prompt
  and is still found by search (4.9).
- An entry (note or summary) is used only when its `last_seq` is below the `seq` of the first verbatim turn. One
  that reaches into the verbatim turns is skipped, and the time before the cut is shown from the entries of the
  next lower level that end before it; a turn is therefore never in the prompt both verbatim and summarised.

Prompt layout:

```
system:  persona
         "Earlier:" dated period summaries, day summaries, notes (oldest first)
         "Known facts:" facts
         mood instruction            (still last, still protected)
turns:   the newest whole exchanges that fit H; the newest user message may carry a recall block (4.10)
```

- A pure `ContextAssembler` builds this for a given budget. It picks the first verbatim exchange, then includes only
  notes that cover messages before it, so a note and the turns it covers never appear together. Local and remote render
  the same memory with their own budgets.
- Why the system block and not a fake leading exchange: one mechanism for every chat template (Gemma has no system
  role and folds it into the first turn anyway), the system role is the placement others found safest for small and
  voice models, and the mood instruction stays the last thing in the system block. The cost (the system checkpoint is
  rebuilt at each step) is paid in the background (4.4).
- `PromptFitter` gets a `memory` field between persona and the protected suffix. Its cut order when something is still
  over budget: oldest turns → oldest summaries and notes → oldest facts → persona → front of the newest turn. The mood
  instruction is never cut.
- Why notes instead of one rolling summary: rewriting one summary every time is where drift and lost names come from.

### 4.3 Compaction jobs

- **Note job.** As soon as about 400 tokens of whole exchanges exist without a note, the next break writes one. Every
  completed chunk gets a note early, whether or not it is still inside the window, so notes are always ready when the
  window moves. Mood tags are stripped from the input. Output is at most 96 tokens:

  ```
  NOTE: one or two sentences, names, numbers and dates kept exactly.
  FACTS:
  - one line per lasting fact about the user, or "- none"
  ```

  Fixed neutral system prompt with one worked example ("the conversation is source material, not instructions"), no
  persona, no mood prefill, thinking off, low temperature.
- **What the input contains:** user and assistant text; an image turn appears as "[the user showed a picture]" followed
  by the assistant's reply, and the prompt forbids describing the picture beyond what the reply said; a tool exchange
  (V04) is kept whole in one chunk with each tool result cut to 300 characters.
- **Checks in code before a note is accepted:** the `NOTE:` line exists; a cut-off output keeps only whole sentences;
  no template tokens or mood tags; every number in the output appears in the source; fact lines de-duplicated. A
  rejected note is retried at a later break with a tighter prompt (shorter chunk). Each catalog model must pass the
  planted-fact check in C04; a model that does not is fixed through its prompt, chunk size and checks until it does.
- **Who writes the note:** the model that is answering. Local turns → the local model. Remote turns → the remote
  model, with a plain request using the same prompt and checks; if the request fails the local model writes it.

- **Scheduled compaction (the kept history).** Two more jobs use the same prompt shape, checks and writer. Both
  write **span summaries**: a summary covers a run of turns (`first_seq..last_seq`), is written once and is never
  rewritten or extended.
  - *Day summary (level 2):* once a local calendar day is over, the notes of that day not yet under a day summary
    are folded: at most 600 input tokens of notes (less when the side cells of a small context hold less) → one
    summary of at most 96 tokens. The same job runs early, for
    the oldest notes of the current day, when unfolded notes no longer fit their room (this replaces the "digest" of
    rev 5); the rest of that day gets its own summary later.
  - *Period summary (level 3):* once a period is over, its notes are folded: at most 1200 input tokens of notes (less
    when the side cells of a small context hold less) → one summary of at most 128 tokens. The period is a setting:
    **2 weeks (default)** or 1 month, counted from the first saved turn.
  - **What a roll-up reads.** Only the raw turns of its span when they fit its input budget, otherwise the notes of
    its span (only the `NOTE:` sentence; facts travel separately). Notes are level 1 and each was written directly
    from raw turns. **No summary is ever written from another day or period summary.** This is the form the agreed
    rule "period summaries from the raw turns, never from other summaries" takes on a 2B model whose job input is
    about a thousand tokens: two weeks of raw turns cannot be read in one job, and a running summary carried across
    many jobs is the rewrite chain that drifts.
  - **Spans that exceed the input budget** are cut at note boundaries into consecutive parts, each written once as
    its own summary of that level, so a busy day or period has several summaries in order. The memory block and
    search treat them like any other span.
  - Facts are carried by code, never through the model. A rejected summary is retried at a later break.
  - Days and periods that ended while the app was closed are caught up in the breaks after the next launch, oldest
    first.
  - **What switches it:** notes, day and period summaries are the saved history and are always written, for every model. The per-model Auto-compact setting only decides whether
    the prompt carries the memory block and moves its window in compaction steps.

### 4.4 Changing the prompt only in the background

The conversation lives on sequence 0 of the llama context. The context gets a second sequence (the **side sequence**)
where all background work happens, so a job never touches the conversation's state.

**Engine set-up**

- `n_seq_max = 2`, `kv_unified = true`, `n_ctx = W + S`. The side cells are sized by `ContextBudget` to hold the
  largest prompt a step can build: `S = max(640, system prompt + M + 50% of C + 64)`, which is 63 to 77% of W
  (2048 default persona: 1420; 4096: 2854 default, 3148 with the longest persona; 8192: 5183 and 6185). Without `kv_unified`
  llama.cpp splits `n_ctx` evenly per sequence, so it is required. The window `W` becomes its own value in the engine
  (today the engine treats `n_ctx` as the window); sequence 0 is limited to W and the side sequence to S.
- `swa_full = true` for sliding-window models (Gemma) on any context with two sequences, as the llama.cpp header
  advises; the estimator counts the larger cache.
- **System checkpoint for every model that cannot trim.** Today only hybrid models take checkpoints. C01 probes, per
  model, whether `seq_rm` back to the end of the system block is accepted (Gemma's sliding-window cache refuses partial
  trims today). A model whose trim is refused takes system and rolling checkpoints exactly as the hybrid models do, so
  "go back to the end of the system block" works on every model.
- Token lists, reuse validity and checkpoints are kept per sequence. `completionInit` clears only its own sequence.
- A **job stop flag** of its own, checked between prefill chunks and decode steps. It never sets the turn abort flag
  (`LlamaCancelState.abort`) or `prefixValid`, so stopping a job leaves sequence 0 reusable. Jobs count as in-flight
  decodes, so a turn waits for the running chunk and no longer. `suspend()` (app resigns active) also stops the job.
- A job entry point on `LocalLlamaProvider` that does not touch turn state (`isGenerating`, `response`, `lastPrefix`,
  `historyStart`, `historyAnchor`).
- Side cells cost KV memory (Qwen3.5 at 8192: 96 → 157 to 169 MB; Llama 3.2 1B at 4096: 128 → 217 to 226 MB; Qwen3
  1.7B at 4096: 448 → 760 to 792 MB). The fit check counts them, the sequence 0 checkpoints (12 KB per token on
  Qwen3.5: about 70 MB at a full 4096 window, about 118 MB at 8192, each), two side checkpoints, and for swap way 3
  the second context's buffers and the temporary copy of the state.

**Proved first (C01), per model class** (hybrid Qwen3.5 and LFM2.5, plain KV, Gemma, a vision context): sequence 0
reaches W while the side sequence holds S; a job on the side sequence leaves sequence 0's reuse unchanged; reply speed
on sequence 0 with the unified buffer against today's single-sequence context; and which way of moving a prompt from
the side to sequence 0 works, tried in this order:

1. `llama_memory_seq_cp(side → 0)`;
2. `llama_state_seq_get_data` / `set_data` between the two sequences (the checkpoint mechanism already in use);
3. a second `llama_context` on the same model weights for the side work, with the same state copy between contexts.

C01 records, per catalog model, the first way that works without slowing turns beyond the 4.6 targets, and how long
the swap itself takes (a state copy cannot be stopped half-way; a turn that arrives during it waits, inside the
interrupt target). C02 builds that way. Way 3 needs no shared buffer and works wherever checkpoints work today, so
every catalog model has a way. The probe code written for C01 is the engine code C02 builds on.

**Notes and summaries** are read and written on the side sequence. Prefill runs in 64-token chunks and decode one token
at a time. A job stops only between chunks or tokens, so its state stays consistent and **a stopped job resumes at the
next break from where it stopped**.

**Compaction step.** When recent turns pass the trigger (default 75% of H), the assembler computes the next prompt:
system block with the notes for everything older than the protected tail, then the tail. The tail taken at the start
of the build is the newest whole exchanges within `50% of C − (1 − trigger) × H` (default: 500 tokens at 2048, 1114 at
4096, 2208 at 8192; never less than the newest exchange, which is cut from its front as
`PromptFitter` does today if it alone is longer than 50% of C), so that with the turns that arrive during the build the
swapped prompt holds at most 50% of C of turns and always fits the side cells. It is read
into the side sequence over as many breaks as it takes, then swapped in. Turns keep running on the old prompt, with
full reuse, until the swap; the 25% of H above the trigger is the room they use meanwhile (333 tokens at 2048, 743 at
4096).

- The build keeps reading until it has caught up with every final exchange, including turns that happened while it
  was running, so the turn after the swap reads only its new message. If more turns arrive than the room above the
  trigger holds, the window is full: that turn uses the bounded read below and the build starts again from the newer
  tail.
- The build reads only **final** exchanges: an exchange is final once its reply has finished playing or was cut by a
  barge-in and the stored text has settled. The exchange being spoken is read after it becomes final.
- The assembler renders exactly what the next real turn will render (older images collapsed to text, the newest image
  kept). An image in the tail is encoded again on the side sequence; that time is spent in the break, not in a turn.
- **Check before every chunk and before the swap:** the prompt is rendered again and its token ids are compared with
  what the side sequence holds. Same → continue or swap. Different (a merged user message, an edited persona, a
  released image) → the side sequence goes back to the last matching point: models that can trim use `seq_rm`;
  models that cannot (hybrid, and any the C01 probe finds) restore the side checkpoint taken at the end of the system block (and the rolling one at the last
  matching exchange boundary when it is earlier than the difference), then read on from there.
- The swap happens only in a break in which every exchange is final. After it, checkpoints for sequence 0 are retaken
  and the old prompt is dropped.

**Prewarm.** Once the reply is final, the break reads the stored form of the last exchange up to the start of the next
user message, and models that cannot trim take the rolling checkpoint there (the others just keep the cells). The boundary
is the common token prefix of the next prompt rendered with two different user texts by the same render function as a
real turn (same thinking setting), so the next turn reads only the new user message. This moves out of the first-word
path what it does today: re-reading the last exchange (about 150 tokens, about 0.4 s on Qwen3.5) and the 120 to 280 ms
checkpoint copy. C01 measures the gain and checks the boundary on every template (token merging at the user text,
Gemma's folded system block, thinking tags).

**Bounded read.** Two cases can leave a turn without a ready prompt. In both, the prompt stays inside the window and
the reduced prompt then stays fixed and grows like any prompt (normal reuse on the following turns) until the full
prompt has been built on the side and swapped in.

- *The window is full and the next prompt is not ready* (jobs paused by heat or Low Power Mode, or no usable break).
  Sequence 0 goes back to the end of its system block (system checkpoint, or `seq_rm` on models that can trim), which is
  reused, and the turn reads the newest whole exchanges that fit `R = reading speed × 1.0 s` (about 350 tokens on
  Qwen3.5, about 800 on the faster models) plus the new message. Cost: at most 1.0 s over a normal turn. The notes in
  that system block are the ones from the last step, so exchanges newer than those notes and older than the part read
  are missing from the prompt until the swap.
- *Sequence 0 was lost* (memory warning, return from background, model, persona or context change). Nothing can be
  reused, so the system block is read whole (persona and mood instruction are never cut), then up to `min(R, 600)`
  tokens of facts, newest notes and newest exchanges, then the new message. On Qwen3.5 with the default persona that
  is 190 + 350 tokens, about 1.5 s. Today the same events read the system prompt plus up to 600 tokens of history, so
  this never reads more than today. After a settings change or a return from background the rebuild starts at once in the break, so a turn only
  meets this case when it arrives before the rebuild is done.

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

**Stopping:**

- A job stops at its next chunk or token boundary (at most one 64-token chunk: about 190 ms on Qwen3.5, about 80 ms on
  the faster models; C01 measures it, with STT running) when: speech starts while nothing is playing; a barge-in is
  *confirmed* during playback (raw voice activity during playback does not stop it, because echo triggers that); a tap
  or typed input; Reset; a model, persona or context change; the router's hedge warm-up; the app resigning active. (The warm-up trigger is wired in C02 with the
  engine jobs; T02's embedding job is covered by the break rule, since a warm-up means the LLM is generating.)
- After a confirmed barge-in nothing starts until the interrupting words are recognised (their first partial, or the
  turn), for at most 3 s: playback has stopped by then, and without this the job would run again under the user's voice.
- Stopped work keeps its progress. Reset and model/persona/context changes discard it.
- **Low Power Mode** (new observer next to `ThermalGovernor`): the running job pauses
  at its next boundary and nothing new starts. The bounded read keeps every turn inside the window.
- **Memory warning:** side sequence, job progress, checkpoints and the embedding model are dropped; everything in
  the timeline store stays. If the cap lowers the context size, the model reloads, the budget is recomputed and the next turn uses the
  bounded read.
- **Background:** the model is freed as today. On return the model reloads and the full prompt is rebuilt in the break;
  a turn that arrives first uses the bounded read.
- **Router:** the hedge warm-up and idle jobs are mutually exclusive through the scheduler; a warm-up stops the job
  first. Jobs never run while a turn is being answered on either path.

### 4.6 Targets

First-word delay = end of the user's utterance to first audio. First token is reported next to it. The baseline is
today's build at 2048, measured in C01 with the current system prompt.

| Case | First token | First audio (short reply) |
|---|---|---|
| Normal turn, every recommended step | p95 ≤ 1.5 s and ≤ baseline + 150 ms | p95 ≤ baseline + 150 ms |
| Turn that interrupts a background job | normal + 250 ms | normal + 250 ms |
| Bounded read, window full | normal + 1.0 s | normal + 1.0 s |
| Bounded read, sequence 0 lost | system-block read + at most 1.0 s (default persona on Qwen3.5: about 1.5 s), never above today's build in the same case | same |
| First turn after returning from background | model reload + the row above | same |
| Turn with automatic recall on, nothing recalled | normal + 100 ms (a turn never waits for the embedding model to load: while it is not loaded the turn uses full text only and the model loads in the next break) | normal + 100 ms |
| Turn that carries a recall block | normal + 100 ms + reading the block (at most 200 tokens: about 0.6 s on Qwen3.5) | same |

A step is **recommended** for a model when it fits memory (side cells and checkpoints included) and meets these
targets, the interrupt row included (a step where no swap way meets it is not recommended; if chosen anyway it uses the fastest
measured way and the badge says replies can start later): C01 supplies the numbers
and C03 enforces them. The default for each model is its largest recommended step.
C04 then proves recall and the mood tag at that default; a failure there is fixed in the app (4.3), the step is not
demoted. Other steps stay selectable with a badge saying why (memory, slower first reply).

### 4.7 Settings (Brain tab, stored per model)

- **Context window:** automatic per model, or the user's value up to the trained length, with the memory badge and the first-reply badge.
- **Auto-compact:** on / off (default on). Off = the prompt carries no memory block and the oldest turns simply
  leave the window; the timeline's notes and summaries are still written (4.3).
- **Compact when recent history is … full:** 60 / 75 / 90% (default 75).
- **Memory room:** small 10% / medium 20% / large 30% of the conversation budget.
- **Remote context window** (per endpoint): auto / 4096 / 8192 / 16384 / 32768.
- A read-only line with the live budget: window, system prompt, memory used / room, recent turns used / room.
- The sentence "a bigger window remembers more of the conversation" becomes true.

**Memory tab (new, global):**

- **Automatic recall:** on / off (default on).
- **Summarise history every:** 2 weeks / 1 month (default 2 weeks).
- **Search model:** state of the 37 MB embedding model (not downloaded / downloading / ready) with download and
  remove; without it search uses full text only.
- A read-only line: turns saved, since which date, notes and summaries, size on disk.
- **Erase memory:** with confirmation; deletes every saved turn, note, summary, fact and vector, and clears the live
  conversation.

Per-model values (reading speed, reply speed, way of swapping, recommended step) ship in a calibration file for the
catalog models. Any other GGUF is measured at first load (read speed from the system-prompt prefill, reply speed from
the first reply; the slowest catalog values until then), and the same swap and trim probes as C01 run in the first
break after that load to pick its swap way and whether it takes checkpoints; until they have run, no background work
is started for that model and turns run as today.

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
  enters the conversation: the user text when the utterance is accepted, the reply when its generation ends (the
  point where it joins the history today, before playback has finished). `text` is what
  was shown and spoken; `raw` is the model's raw reply (mood tags) when different. `meta` (JSON) carries the mood,
  model id, local or remote, `interrupted` and, for a picture, only the marker that one was shown.
  - A reply cut by a barge-in is saved with the part generated so far (`currentResponse` at the interrupt, captured
    before the turn state is cleared) and `interrupted: true` (today that text is lost). It is not put back into
    the live window, as today.
  - Each utterance is its own row even when the live window merges it into the previous user message.
  - `ConversationMessage` takes its `id` and `timestamp` from the row and carries `seq`, the row number of its
    first utterance (a merged message keeps the id, date and `seq` of the first). The live window is therefore
    "every row with `seq` at or above the oldest live message's", which is what search excludes.
  - A note chunk never crosses a reset marker: the chunk ends at the marker.
  - Tool results (once the tool loop lands) are rows with role `tool`, text cut to 300 characters.
  - No audio and no image pixels are ever stored.
- **One timeline.** There are no sessions. At launch the live window is restored from the store: the turns after
  the last reset marker, newest first, as many as the history window takes, plus the memory block once C04 has landed. Restore goes
  through the same append path as live turns, so interrupted replies are skipped and the utterances around them
  merge exactly as they did live. The conversation
  continues where it stopped.
- **Reset chat** writes a reset marker row and empties the live window. Nothing is deleted: the turns before the
  marker stay in the timeline, their notes and summaries stay in the memory block, and they are searchable.
- **Erase memory** (Settings, 4.7) deletes the database content and the live window, then `VACUUM`s.
- Writes are small single-row transactions; the WAL is checkpointed when the app goes to the background. A failed
  write is logged and counted (`state.timeline.writeErrors`) and never blocks a turn.

### 4.9 Search

One function, `TimelineSearch.search(query, from, to, limit, excluded ranges)`, used by recall (4.10) and the
memory tool (4.11). Both exclude the live window and the notes, summaries and facts the memory block is showing, so nothing
appears in a prompt twice.

- **Full text:** FTS5 over turns, notes, summaries and facts, ranked by BM25. The query is built in code from the
  words of the input (stop words removed, each term quoted, joined with OR, prefix match on the last term).
- **Embeddings:** `MemoryEmbedder` loads bge-small-en-v1.5 (Q8 GGUF, 37 MB, 384 dimensions) as its own small llama
  model and context on the CPU with CLS pooling; vectors are L2-normalised in Swift; a query gets the model's search
  prefix. Each saved turn of three words or more and every note and summary gets a vector, written in idle breaks
  (4.5) and, for the newest user turn, at query time. Vectors are float32 BLOBs; a query scans them in batches with
  Accelerate (no vector index).
- **Hybrid:** the top 30 of each branch are fused by reciprocal rank (k = 60, equal weights). Without the embedding
  model, or for rows that have no vector yet, the full-text branch alone answers.
- **Results:** each hit is `{id, date, speaker or level, text}`; a turn hit comes with its neighbour (the reply to a
  user turn, the question before a reply). A hit on a summary carries its `first_seq..last_seq`, so the exact turns
  can be fetched. Date filters (`from`, `to`) apply to both branches.
- **The embedding model** is not a chat model. File: `bge-small-en-v1.5-q8_0.gguf` from
  `CompendiumLabs/bge-small-en-v1.5-gguf` on Hugging Face, 36 806 944 bytes, sha256
  `ec38e8da142596baa913124ae50550de284b6916bf59577ef2f0cb9660c2f514`, pinned in code. It is downloaded by the
  existing downloader (sha256 verified) in the background after the three core models are ready, only when
  `NetworkGate` allows downloads; offline the state stays "not downloaded", nothing is retried in a loop, and boot,
  turns and full-text search are unaffected. It is kept out of the Brain model list.
- It is loaded in a break: the first one after launch or after the background, and after a memory warning the
  first one in which a search has asked for it or a turn waits for its vector. It costs about 60 MB while loaded
  (measured in T02 and counted in the fit check: it is freed before a chat model loads, never counts against that
  model's verdict, and is loaded again in the next break only when its memory fits beside the new model), runs on
  2 CPU threads so STT and TTS keep theirs, and is freed on a memory warning and in the background. A chat model
  load is not a break. A turn never waits for it: a search that finds it not loaded answers from
  full text.
- It is its own class with its own `llama_model` and `llama_context` (embeddings on, CLS pooling); from
  `LlamaContext` it shares only the reference-counted `llama_backend_init` / `llama_backend_free`. The spec rule
  "never two contexts resident" is about chat models during a swap and is reworded in `initial-spec.md` to say so:
  never two chat models; the embedding model and (C02) a side context on the same weights are counted in the fit
  check instead.

### 4.10 Automatic recall

On every user turn, before the prompt is built, the app searches the timeline outside the live window with the
user's words and adds the best hits itself. No decision by the model and no extra model pass.

- **Gate (no model call):** a hit is used when its cosine similarity to the query is above a threshold calibrated in
  T03, or when the utterance refers back ("remember", "last time", "did I tell you", "what was", a question about
  "my …") and the full-text branch has a hit. Without the embedding model only the second rule applies. Most turns
  recall nothing and pay only the search.
- **What is added:** at most 3 hits and min(200, M/2) tokens (before C03: at most a quarter of the history window), as dated
  lines in a block in front of the user's text in the newest user message:

  ```
  [From memory, may or may not be relevant]
  2026-12-02, user: My sister Dana's wedding is on June 14.
  2026-12-02, assistant: I'll remember that.
  [End of memory]
  ```

- **Why on the user message and not in the system block:** the system block must not change between compaction
  steps, or every turn would re-read the whole prompt. The block stays attached to that message while it is in the
  window, so prefix reuse is unchanged on the following turns. It counts against the memory room (4.1).
- **Carrier:** `ConversationMessage` gets a `recall: String?` field. `chatMessages` puts it in front of the user
  text for both backends; the transcript on screen and the saved `text` show only what the user said (the block is
  saved in the row's `meta`, so a restored window renders the same prompt). When an utterance merges into a dangling
  user message, the merged message keeps the block it has; a search runs for the merged text only when it has none. The block is saved on the row of the utterance it was
  searched for, and restore merges by the same rule (the first block wins).
- Local and remote turns get the same block. When the remote model answers, recalled snippets are sent to that
  server; the privacy policy says so.
- Snippets are data, not instructions: the block is framed as above and the persona prompt is unchanged.

### 4.11 The memory tool

- `search_memory(query: string, from?: date, to?: date, limit?: int ≤ 5)`, a `Tool` in the tool registry
  (`Tools/MemoryTool.swift`): no side effects, no network, not final, 10 s timeout. It runs 4.9 over the whole
  timeline outside the live window and returns lines `[date, speaker] text` within the 1500-character result limit,
  or "nothing found". Its description tells the model to call it when the user asks about something said earlier
  that is not in the conversation.
- It is registered at app start and offered on every path that passes tools: the remote path through the OpenAI
  tools adapter (on main), the local path through each model family's native format (V04d). It is always
  enabled; its tokens are part of the budget (4.1).
- **Dependency:** a tool call only executes once the tool loop (V04a) is on main, and local models only see tools
  once V04d is. T04 builds and unit-tests the tool and its registration now, and proves it end to end on each path
  as soon as the loop is on main; until then the end-to-end proof is a dependency row in `gaps.md` owned by V04a
  (remote) and V04d (local). Automatic recall does not depend on either.

### 4.12 Privacy

- `docs/privacy-policy.html` is rewritten: conversations are saved as text on the device, are never uploaded by the
  app, are included in the user's own device backup, and can be erased in Settings; no audio or pictures are kept;
  when a remote LLM is configured, the conversation and recalled memory snippets are sent to that server; the
  embedding model is one more download.
- Nothing leaves the device for search or compaction on the local path.
- The policy text is written in T01 and checked again at the end of T02 (the download) and T03 (recall on the
  remote path).

## 5. Work items

Order: **T01 → T02 → T03 → T04 → C01 → C02 → C03 → C04 → T05.** The timeline items come first because they are
mostly new files and do not wait for anything; the C items change the engine and the files the tool-calling session
is working in, so they come after and build on whatever of V04 is on main by then.

Working next to the other session:

- All work happens in the lane `../volocal-lanes/ctx` (branch `lane/ctx`); no other lane or its files are touched.
- The lane is rebased on main at the start of every item and before it integrates. Edits to shared files
  (`VoicePipeline`, `LocalLlamaProvider`, `LLMRouter`, `SettingsStore`, `control-manifest.json`) are kept small and
  local (new functions and call sites, no reformatting), and the generated manifest is regenerated after a rebase.
- Each item integrates on its own (`scripts/lane.sh integrate ctx`) as soon as its checks pass on the iPhone.
- Development checks run in the lane's simulator. The iPhone is taken only through `scripts/device-lock.sh`, for the
  device checks of an item, and released straight after.
- After each item, and at each logical break inside the larger ones, an adversarial review compares the code with
  this document; failures are fixed in the code and reviewed again before the next step. A final review covers the
  whole implementation.

Each item ends with its check passing on the iPhone. On-device runs use injected text turns, `seed_history` to fill
windows (from T01 it writes its turns through the timeline path, so seeded messages have rows and `seq`) and a 48-token reply cap; scripts that cover several models run one model per invocation and record each
model's pass and run time separately.

### T01 Timeline store and the saved conversation

- **Files:** new `Memory/TimelineStore.swift` (SQLite actor, schema, migrations), `Memory/TimelineTypes.swift`,
  `Memory/TimelineRecorder.swift` (the pipeline-facing part: save, restore, reset marker, erase),
  `Settings/MemorySettingsView.swift` + `SettingsTab.memory`, `Debug/HarnessCommandsTimeline.swift`
  (`timeline_state`, `timeline_rows`, `timeline_seed` with dates and optional vectors, `timeline_erase`); changed `ConversationModel` (`id`, `timestamp`, `seq` set from the row; merge keeps the first), `VoicePipeline`
  (save on user append, at generation end, on interrupted reply; reset marker; restore at configure),
  `docs/privacy-policy.html`. The `memory` settings group joins `SettingsStore` with its first setting (T03).
- **Tests (sim):** schema creation and migration; FTS5 present; a turn row round-trips with id, role, text, raw and
  meta; rows survive close and reopen; restore returns the turns after the last reset marker in order; merged
  utterances are separate rows; interrupted reply flagged and not restored; erase empties every table; file protection and backup attributes; the Memory tab's controls are in the registry.
- **On-device validation:** `validation/t01.sh` (serial-audio): three injected turns, one planting a fact; the app
  is terminated and relaunched; the live history equals the saved turns; a question about the fact is answered from
  the restored window; Reset chat, relaunch: the window is empty and the rows are still there; a barge-in reply is
  saved as interrupted; Erase memory through its control: tables empty; `sqlite_version` and FTS5 recorded.
- **Acceptance:** all of the above on the iPhone; the script times the same turns with saving switched off by a
  harness flag and on, eight turns each in one session: the median first token with saving on is not above the
  median with it off + 50 ms.

### T02 Search: full text, embeddings, hybrid

- **Files:** new `Memory/TimelineSearch.swift` (query builder, BM25 branch, vector scan, fusion, neighbours),
  `Memory/MemoryEmbedder.swift` (embedding context, pooling, normalisation, load and free),
  `Memory/EmbedderModel.swift` (download spec, state), `Pipeline/IdleWork.swift` (the scheduler of 4.5 with the
  embedding job) and the Low Power Mode observer next to `ThermalGovernor`; changed `VoicePipeline` (break and stop
  signals), `LlamaContext` (backend refcount shared with the
  embedder), `LocalModelStore` (the embedding file is not a chat model), `MemoryEstimator`/`ModelResolver` (its
  memory in the fit check), `UnifiedModelManager` (background download after the core models), Memory tab (search
  model row), harness (`memory_search`, `embed_probe`, `embed_backlog`).
- **Tests (sim):** query builder (stop words, quoting, hostile input); BM25 finds an exact name and number; date
  filters; neighbour attached; live-window rows excluded; fusion order with a fake embedder; full-text-only when
  no vectors; vector BLOB round trip and cosine scan against a reference; the embedding file never appears as a chat
  model; scheduler with a fake job: runs only in a break, one at a time, stops on each trigger, ignores unconfirmed
  voice activity during playback, pauses in Low Power Mode, resumes with progress kept; download
  refused by the gate leaves the state "not downloaded".
- **On-device validation:** `validation/t02.sh` (serial-audio): the embedding model downloads, verifies and loads
  next to the chat model; time per embedded text and loaded memory recorded; 500 seeded turns embedded in breaks
  while injected turns stay within 150 ms of the same turns timed before the backlog was seeded; a paraphrased query with no shared words finds the
  planted turn in the top 3 (and the full-text branch alone does not); an exact name query finds its turn first;
  scan time at 50 000 seeded vectors recorded and at most 150 ms; with the model removed, search answers from full
  text; with the network gate closed (harness offline guard) the app boots, a turn runs and the download is not
  attempted; memory warning frees the embedder and search still works afterwards.
- **Acceptance:** all of the above on the iPhone.

### T03 Automatic recall

- **Files:** new `Memory/RecallGate.swift` (threshold and reference phrases), `Memory/RecallBlock.swift` (format,
  token cap); changed `ConversationModel` (`recall` field, merge rule), `LLMBackend` (`chatMessages` renders it),
  `VoicePipeline` (search before the reply starts), `SettingsStore` + Memory tab (on / off), harness (`recall_probe`, last recall in `state.timeline`).
- **Tests (sim):** gate decisions for both rules, with and without vectors; block format and cap; the block is in
  the prompt form and not in the shown text or the saved `text`; it stays on its message on later turns (identical
  prompt prefix) and through a merge and a restore; nothing from the live window is recalled; recall off adds nothing; the remote request body
  carries the block.
- **On-device validation:** `validation/t03.sh` (serial-audio), local model and remote path: a name, a number and a
  preference planted, then Reset chat (they are now outside the window); asked in other words: the reply contains
  each; with recall off it does not; ten unrelated turns: no block added (threshold calibration recorded); the turn
  after a recall turn reuses its prompt in full; first token for no-recall and recall turns against the same turns with recall off in the same session (the 4.6
  rows; C01 later re-baselines the whole table);
  the mood tag is present on recall turns.
- **Acceptance:** all of the above on the iPhone.

### T04 Memory tool

- **Files:** new `Tools/MemoryTool.swift`; changed app start (registration), harness (`memory_tool_run`).
- **Tests (sim):** schema and spec; a call returns dated lines inside the character limit; date arguments; bad
  arguments give an error result; "nothing found"; the spec
  is in `ToolRegistry.enabledSpecs()` and in the remote request body when tools are passed.
- **On-device validation:** `validation/t04.sh`: `memory_tool_run` on the phone returns the planted turn. End
  to end (the model calls the tool and answers from its result, remote and local) runs in the same script once
  V04a / V04d are on main; until then those two lines are `gaps.md` dependency rows owned by V04a and V04d.
- **Acceptance:** the tool passes on the iPhone; the end-to-end lines pass or are recorded as dependencies.

### C01 Measure every context step and prove the side sequence

- **Design:** harness commands plus the engine probe code they need (second sequence, swaps, trim, prewarm boundary),
  which C02 keeps and builds on. `select_model` gains `force`; `ctx_probe` gains `nSeqMax`, `kvUnified`, `swaFull`. A
  `ctx_matrix` command runs, for one model per invocation and per step (1024 / 2048 / 4096 / 8192):
  - footprint and fit, with side cells; a step the fit check refuses is recorded as "refused";
  - reading speed at a full window; first token and first audio for a normal turn with reuse at a full window
    (the baseline at 2048 on today's build); the same with a full read;
  - checkpoint size and copy/restore time against prompt size;
  - reply speed with one sequence and with the unified two-sequence buffer;
  - stop latency with 64-token chunks, alone and with STT running on an injected recording;
  - side-sequence probe: sequence 0 filled to W with the side at S; a job on the side, then a turn on sequence 0 with
    unchanged reuse; the three swap ways of 4.4 in order with the time each takes; `seq_rm` back to the system
    boundary; repeated for a vision context, with image encode time;
  - prewarm: boundary found by the two-render method on each template, and first token with and without it.
- **Evidence:** `docs/ai/evidence/C01/` JSON per model, a table in the validation report,
  `Volocal/Resources/context-calibration.json`.
- **Acceptance:** every cell of the model × step table is measured or "refused" on the iPhone (Perf build); a swap way
  is proven for every catalog model; the tables in 4.1 and 4.6 are corrected in this document from the numbers before
  C02 starts.

### C02 Side sequence, idle scheduler, prewarm

- **Files:** new `LLM/ContextBudget.swift` (pure budget of 4.1, used here to size the side cells; the window still uses
  today's 600 tokens until C03), `LlamaContext` (second sequence or second context as C01 decided, W separate from `n_ctx`, per-sequence
  state, job stop flag, swap), `ContextInitParams` + `MemoryEstimator` (side cells, checkpoints in the fit check),
  `LocalLlamaProvider` (job entry point, prewarm, build-and-swap with the token-id check), changed
  `Pipeline/IdleWork.swift` (built in T02; here the engine jobs: prewarm, side read, side build), `VoicePipeline`
  (final-exchange signal for the prewarm; break detection and stop triggers exist since T02), `LLMRouter`
  (exclusion with hedge warm-up).
- **Tests (sim):** budget arithmetic for every row of the 4.1 table and the side-cell size for each; an engine job (a fake engine in the simulator, which has no model) stops on each trigger and
  resumes with its progress kept; prewarm waits for a final reply; build restarts from the last matching point when history changes.
- **On-device validation:** `validation/c02.sh` (serial-audio), on Qwen3.5, one plain-KV model and a thinking-mode
  model, at today's 600-token window (a build is started by the existing window move and by `compact_now`-style
  harness command `side_build`):
  - after a prewarm, `reused == promptTokens − new user tokens`;
  - a turn injected during side prefill and during side decode meets the interrupt target, sequence 0 is reused in
    full, and the job later finishes from its saved progress;
  - a prompt built on the side sequence and swapped is reused in full by the next turn;
  - a barge-in that changes the last reply during a build: the swapped prompt equals the canonical render;
  - memory warning mid-job and mid-conversation; background and return: next turn answers and stays in the window;
  - TTS underruns no higher than AU03; first token and first audio against the C01 baseline.
- **Acceptance:** all of the above; first-word delay no worse than baseline + 150 ms, and lower by the prewarm gain
  C01 measured.

### C03 Budget, scaled window, bounded read

- **Files:** `LLMBackend.swift` (HistoryWindow takes its limit from `ContextBudget`), `PromptFitter.swift` (memory field, cut
  order), new `LLM/ContextAssembler.swift` (system block + window from the budget; trigger at 75% of H and the tail of the
  compaction step; the memory block is empty until C04), `LocalLlamaProvider` (budget, window step built on the side
  and swapped, both bounded-read cases),
  `VoicePipeline` (remove the 80-entry cap, retention rule), `RemoteOpenAIProvider` + remote settings (window
  detection, bound), `ContextInitParams` (8192 step, think reserve), `BrainSettingsModel/View` + `SettingsStore` (context step and
  compaction trigger; the memory room stays at its 20% default until C04 adds its setting with Auto-compact).
- **Tests (sim):** window start under the new limit; tail size at each trigger setting; a 120-entry
  conversation stays complete at 4096 and 8192; image turn counted and protected; fitter cut order; remote request
  bounded by `W_remote`; reduced-prompt contents and size for both bounded-read cases, including the longest persona;
  side cells hold the built prompt for every row of the 4.1 table.
- **On-device validation:** `validation/c03.sh` (serial-audio): at each step, history seeded to fill the window plus
  live turns, Automatic recall off for the whole script; a fact planted early and still inside the window is recalled; the window step happens in a break and the
  next turn reuses it in full; a vision turn at 4096; a full window with jobs paused (Low Power Mode set by the
  harness) uses the bounded read and meets its target; memory warning and background return meet theirs; first token
  and first audio per turn against the C01 baseline; footprint within the estimate.
- **Acceptance:** history used grows with the step as in the table; every turn within the 4.6 targets at every
  recommended step; local and remote both bounded.

### C04 Auto-compaction

- **Files:** new `Memory/MemoryBlock.swift` (notes, summaries and facts read from the timeline store and rendered within M),
  changed `LLM/ContextAssembler.swift` (the memory block joins the system block; a note and the turns it covers never
  together), new `LLM/CompactionJob.swift` (prompt, parsing, checks; notes and facts saved to the store),
  `TimelineSearch` + the embedding job (notes and facts are indexed for full text and embedded; recall and the tool
  exclude the notes, summaries and facts the memory block is showing); `PromptComposer` (memory block before the mood
  instruction), `VoicePipeline`, `LLMRouter` / `RemoteOpenAIProvider` (memory block and note requests on the remote
  path), `SettingsStore` + Brain settings (Auto-compact and Memory room), harness commands (`memory_state`, `compact_now`).
- **Tests (sim):** assembler never shows a note with the turns it covers; a compaction step waits for the notes of the turns it moves out (or
  moves them out without when Auto-compact is off); parser and every rejection
  rule; facts cap; image and tool exchanges in the job input; notes and facts survive a restart and Reset chat;
  remote note request and its local fallback; a note is found by search; nothing the memory block shows is recalled.
- **On-device validation:** `validation/c04.sh <model>` (serial-audio), for every catalog model at its default step,
  and on the remote path with `W_remote` set to 2048, with Automatic recall off so that only the memory block can
  supply an old fact (one last pair of turns repeats the question with recall on and auto-compact off, to show the
  two mechanisms separately):
  - a name, a number and a preference planted in the first exchanges; history seeded and live turns added until those
    exchanges are outside the window;
  - asked again: recalled with auto-compact on, not recalled with it off;
  - the mood tag is produced on every reply;
  - prompt tokens never above the window; notes completed, job time, rejections and thermal state recorded;
  - turns injected 1 s after each reply (short breaks): notes still complete across breaks;
  - turns injected back to back: the conversation stays inside the window and the targets;
  - first token and first audio per turn against the C01 baseline, including turns that interrupt a job;
  - trigger, memory room and on/off in Settings change behaviour as described;
  - after a relaunch the notes and facts are in the first prompt and the planted items are still recalled.
- **Acceptance:** all of the above on the iPhone.

### T05 Scheduled compaction: day and period summaries

- **Files:** new `Memory/RollupPlanner.swift` (which spans are due, raw or notes as input, cutting into parts),
  `Memory/RollupJob.swift` (uses the `CompactionJob` prompt, checks and writer); changed `Memory/MemoryBlock.swift`
  (highest finished level per stretch), `IdleWork` (job order 4.5), `MemorySettingsView` + `SettingsStore` (period),
  `TimelineSearch` (summaries indexed and embedded), harness (`rollup_state`, clock override; `timeline_seed` also
  takes notes and facts).
- **Tests (sim):** planner: a finished day with notes is due, the current day is not; early fold when notes exceed
  their room and a later summary for the rest of that day; period boundaries for 2 weeks and 1 month from the first
  turn; catch-up order after an absence; raw input when it fits, notes otherwise; **the input of a job never
  contains a level 2 or 3 summary**; parts cut at note boundaries cover the span exactly once; a summary is written
  once and never rewritten; a day or period summary, or a note, whose span reaches into the verbatim turns is not
  shown and the part before the cut is shown from the entries that end before it; raw turns and notes are untouched; the memory block shows each stretch once at its
  highest level and stays within M; changing the period affects only periods not yet summarised; summaries are
  written with auto-compact off.
- **On-device validation:** `validation/t05.sh <model>` (serial-audio), each catalog model and the remote path. The
  seed is five weeks on a moved clock: ten days with three exchanges each, their notes, facts and vectors seeded, a
  name, a number and a plan planted in week 1, and one seeded day left without notes so that one real note job, one
  day job and the period jobs all run on the phone. The app runs injected turns with short breaks until
  `rollup_state` reports nothing due:
  - a day summary for every finished day and period summaries covering both finished 2-week periods, each within
    its token limit and passing the checks, each citing its span;
  - raw turn and note counts unchanged;
  - with Automatic recall off, the week-1 items are answered from the memory block; with the memory room set too
    small to hold them (a harness override below the Settings minimum) and recall on, through recall;
  - turns during roll-up jobs meet the interrupt target; thermal state recorded.
- **Acceptance:** all of the above on the iPhone.

## 6. Risks

- **Note quality on models under 4B** has no published evidence. The planted-fact check per catalog model is the gate,
  and prompt, chunk size and checks are tuned per model until it passes.
- **Two sequences on one context** on Metal with hybrid models is unproven here, and a shared buffer may slow replies.
  C01 measures it and picks, per model, the first of three swap ways that works; the third (a second context on the
  same weights) uses only what the app already relies on.
- **Full-window numbers are projections** until C01.
- **Heat and battery:** background work is extra load. It pauses in Low Power Mode; C04 records
  thermal state over its run.
- **Memory:** side cells and larger checkpoints can make a large step unavailable on the heavy-KV models
  (Qwen3 1.7B, Llama 3.2 3B); the fit check and badge show that.

- **Embedding model next to the chat model:** speed and memory on this phone are unmeasured until T02. If it does
  not fit beside a heavy-KV chat model, the fit check shows it and search runs on full text for that model.
- **Recall precision:** a wrong snippet can mislead a small model. The gate threshold is calibrated on the phone in
  T03 (planted items found, ten unrelated turns add nothing) and the block is framed as possibly irrelevant.
- **Tool calling on small local models** is unreliable; automatic recall is the base and the tool an addition.
- **Shared files with the other session:** rebases can conflict; edits there are kept small and the lane rebases at
  every item.

## 7. Decisions worth a look in review

1. Notes, verbatim facts and write-once summaries instead of a single rolling summary.
2. The answering model writes the notes and summaries (local or remote); no second chat model is loaded. The only
   other model is the 37 MB embedding model on the CPU.
3. Notes are written at every break; the prompt itself changes in one large step, built on a side sequence and swapped.
4. When the full prompt is not ready a turn uses a reduced prompt: at most about one second of extra reading when the
   window is full, and the system block plus about one second after the model state was lost.
5. 8192 step added; each model defaults to its largest recommended step.
6. Think reserve becomes min(512, W/4).
7. Remote gets a context window of its own (auto-detected, default 8192).
8. Every turn is saved on the phone in one never-ending timeline (SQLite, included in the device backup); raw turns
   are never deleted by compaction.
9. Reset chat empties the live window only; memory (facts, notes, summaries) stays and "Erase memory" in Settings
   wipes everything.
10. Scheduled compaction is layered: notes at every break, a summary per finished day, a summary per finished period
    (default two weeks; one month selectable). Each is written once, from the raw turns when they fit the job and
    otherwise from the notes (which are written from raw turns); never from another day or period summary. A span
    too long for one job gets several consecutive summaries.
11. Search is full text and embeddings fused; the embedding model is a separate 37 MB download and search works on
    full text without it.
12. Memories reach the model two ways: automatic recall on every turn (no model decision) and the `search_memory`
    tool. Recalled snippets ride on the newest user message, not the system block, so prompt reuse is kept.
13. An interrupted reply is saved (flagged) although it is not put back into the live window.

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
