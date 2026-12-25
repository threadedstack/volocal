# knowledge_search: spec and plan

Status: **draft for approval, nothing built.** Lane `ks` (worktree `../volocal-lanes/ks`, branch `lane/ks`, from main, with main `77553382` merged in).

Scope, from the task document: the `knowledge_search` tool and its registration, the Brave web search behind it, the offline search behind it, and knowledge packs (format, download, install, remove, the screen for them). Nothing else.

Words used below:

- **Passage**: 20 to 55 words of an article, whole sentences.
- **Vector**: the 384 numbers the search model turns a text into.
- **Closeness**: the cosine of two vectors, from 0 (unrelated) to 1 (same meaning). It is the number memory search already ranks by.
- **Rank fusion**: how memory search merges its keyword list and its vector list into one. Each list gives a row 1 / (60 + its place); the sums decide the order.

---

## 1. Decisions

| Question | Decision |
|---|---|
| Brave key | Proposed: a **user-supplied key**, typed in Settings, kept in the Keychain. Section 4 sets it beside the small-server option, with the tradeoffs. |
| Brave endpoint | **LLM Context** (`context_threshold_mode=strict`, `maximum_number_of_urls=3`). Measured on 60 real questions (section 3). |
| Weak web matches | Brave returns pages for every question, so the app sends a web result only if its closeness to the query is at least **0.76**, measured with the shared search model (section 3). |
| Web timeout | Proposed: **2 seconds** for the whole request, then offline search. A phone that knows it is offline skips the web with no wait. |
| Embedding model | The model memory search already loads (`bge-small-en-v1.5`, the same file, settings and query prefix). No second model. It is always on the phone and always loaded (section 6, item K00). |
| Embedding search in SQLite | The memory search's own way: vectors as float32 blobs in an ordinary table, scanned with Apple's Accelerate maths library. **No SQLite vector extension** (section 11 lists the ones looked at). |
| Where passages live | A second database file, `knowledge.sqlite`, opened by the same store class, with the same two search tables. |
| Hybrid search | The memory search's keyword branch, vector branch and rank fusion, reused. One stage is new: candidate articles are picked first and only their passages are scanned (section 6). |
| Packs | A **General** pack (999 articles) offered at first launch, plus **11 topic packs**. Full article text from Wikipedia's Vital Articles lists. |
| Hosting | Release assets of a public GitHub repo, with a small catalog file the app reads. |
| Settings | A new **Knowledge** tab: web key, the list of packs with a filter, credits. |
| `look`, then `knowledge_search` | The trained chain cannot happen on main, because a `look` result ends the tool rounds. `look` stops doing that (section 2, item K05). |
| When the model calls it | The call threshold is measured for the offer that holds `knowledge_search`, with the memory tool's method (section 2, item K05). |

**To know before approving:**

1. **The web cut has a thin margin.** 0.76 was picked on the first 30 questions, where any value from 0.745 to 0.766 gives the same result. On 30 new questions it emptied 9 of the 10 questions that have no answer and lost 1 of 20 answers (section 3).
2. **The minimum score for packs stops only one kind of unanswerable question.** Measured: a question on a subject the packs do not hold gets an empty list. A question about a subject the packs do hold, asking a fact that is not in the article, cannot be told apart from a good answer by any score tried. A cut strict enough to stop those threw away 9 of 28 right answers. The plan proposes the cut that keeps the right answers (section 7).
3. **The article stage is new code beside the shared search.** With every pack installed there are about 2 million passages, and the shared scan would take about 2.5 seconds per search. The task itself asks "how the best articles for a query are found". The stage uses the same model, the same table and the same scan, but memory search has no such stage today. Section 6 says exactly what is shared and what is new.
4. **Registration changes what checks of other items expect, and changes `look`.** `look` no longer ends the tool rounds. So on the pass after a picture the prompt no longer ends in `[mood:`, the model may call a tool there, and the request to a remote model no longer says not to call (section 2). Section 12 lists every check this touches.
5. **The search model becomes a required download that is always loaded (item K00).** That takes out things the memory work built: the Search section of Settings → Memory (Download and Remove of the search model), the keyword-only answer when the model is not loaded, and the steps of the memory checks that assert them. Section 6 lists each.
6. **The General pack is not small.** It is 999 full articles, 0.41 GB to download and 0.57 GB on the phone, larger than 8 of the 11 topic packs (only Biology and People are bigger). It is the smallest of Wikipedia's lists that covers every field in some depth. The next list down has 100 articles (about 0.04 GB at General's size per article).

---

## 2. The tool

`Volocal/Tools/KnowledgeTool.swift`, a `Tool` like `MemoryTool`.

- `name = "knowledge_search"`, the description from the task document, one required string field `query` with no help text. `ToolJSON.openAIFunction` (`Volocal/Tools/Formats/ToolJSON.swift:349-358`) then renders the definition exactly as given. A test compares the rendered string with the literal, byte for byte.
- Always offered (`enabled` true, `needsNetwork` false), as `search_memory` is (`Volocal/Tools/MemoryTool.swift:37`), so it is on offer offline and `ToolLoop.execute` never refuses it.
- Not `final`: the model speaks after reading the result.
- No per-tool timeout. The only time limit is the web timeout inside the tool.
- `maxResultChars = Int.max`. The default (1500) would append "... (truncated)" and break the JSON. The tool bounds its own output: at most 3 results of one passage each.
- Registered in `VoicePipeline` after `memoryTool` (`Volocal/Pipeline/VoicePipeline.swift:151`). It runs through the existing tool loop. Registration is the last step (item K05), because it changes what existing checks expect (section 12).
- Several calls in one turn (the contract: "trained up to 4", "one result per call, in the same order") need no change: the loop already runs every call of a step and returns the results in call order (`Volocal/Tools/ToolLoop.swift:5-6, 40-41`), and the loop sets no cap on the calls of a step. The model's call format sets one: 4 for Qwen3.5 (`Volocal/Tools/Formats/Qwen35ToolFormat.swift:7`), which is the contract's number. A K01 test runs two `knowledge_search` calls in one step and gets two results in that order.

### `look`, then `knowledge_search`

The training contract: "After a result, the model may call another tool before it speaks. Allow at least 3 rounds per user message. `look` followed by `knowledge_search` is a trained pattern." Its check 4: "Show an object and ask a fact about it. Expect `look`, then `knowledge_search`, then one spoken reply."

On main this chain cannot happen. `look` is marked `final` (`Volocal/Tools/LookTool.swift:13`, and both of its results, `:18` and `:21`), and a step whose results are all `final` ends the tool rounds (`Volocal/Tools/ToolLoop.swift:25`). The pass after a picture offers no tools, so the model can only speak.

K05 changes that one thing: `look` is no longer `final`. The pass after a picture offers the tools again, and the model either speaks or calls `knowledge_search` about what it saw. The limit of 3 rounds stays (`ToolLoop.maxRounds`); it is the contract's number. Nothing else about `look` changes: its definition, its description, its result and when it is offered stay as they are.

What follows from it. The tool definitions in the prompt of the pass after a picture do not change: they are written into the prompt on every pass today (`Volocal/LLM/LocalLlamaProvider.swift:955`). Three things on that pass do change, because it now offers tools:

1. **How the reply starts.** Today that pass offers no tools, and its prompt ends in the opening of the mood tag, `[mood:` (`LocalLlamaProvider.swift:1081-1084`). With tools on offer the prompt does not end in it, and the model's first token decides between a call and the mood tag (`:1077-1080`). That is the form every pass that offers tools has today.
2. **The call decision.** Today the call opener is forbidden on that pass (`:1123`). With K05 the decision against the threshold and the call grammar run there (`:1152`, `:1165-1167`).
3. **The request to a remote model.** Today the request of that pass tells the server not to call (`tool_choice: "none"`, or for a llama.cpp server a ban on the opener token, `Volocal/LLM/RemoteOpenAIProvider.swift:155-160`). With K05 it does not.

No line of the two provider files changes for this: the pass takes the branch every pass with tools takes. A question the picture alone answers must still end in one spoken reply; the checks that run `look` turns run again with their expectations unchanged and prove it on the phone (section 12).

### When the model calls it

The app decides "call or speak" from the model's own probability of the call opener, against a threshold that belongs to the set of tools on offer (`Volocal/Tools/NativeToolCalling.swift:50-53`). The memory tool alone on offer has its own measured value (0.166). Every other set gets 0.35, which was fitted on `look` phrases.

Registering `knowledge_search` makes the normal offer two tools. Without a change the memory tool would fall back to 0.35 (measured with the memory tool alone on offer, 0.35 called for 15 of 42 memory questions), and nothing would be known about fact questions.

K05 measures a value for the offer `search_memory` + `knowledge_search` the way the memory work measured its own (`docs/ai/evidence/T04/call-calibration.json`, `VolocalTests/MemoryCallThresholdTests.swift`):

- **Phrases:** `VolocalTests/Resources/knowledge-phrases.json`, in the memory set's three groups and sizes (core 12, calibration 42, held-out 36), so the memory work's rule and its test apply as they are. Each row expects `knowledge` (a fact question), `memory` (a memory question, taken from `memory-phrases.json`) or `none` (a sum, chat or an opinion: what the description says not to call it for). The memory set counts fact questions such as "Who wrote Romeo and Juliet?" as unrelated; here they expect `knowledge`.
- **Measurement:** the harness command `tool_decide` on the phone gives the opener's probability for each phrase with both tools on offer, and again with all three on offer. The table is committed as `docs/ai/evidence/K05/call-calibration.json` with the model's name.
- **Rule:** the memory work's. On core and calibration, the value with the largest gap between the share of `knowledge` and `memory` phrases that call and the share of `none` phrases that call; ties go to the higher value. The held-out phrases are never used to choose.
- **Code:** one more case in `threshold(for:)` and one constant. A unit test recomputes the constant from the committed table.

The offers that hold `look` keep 0.35, as on main, on one condition that K05 checks on the same phrases with all three tools on offer: at 0.35, the share of `knowledge` and `memory` phrases that call is at least the share that call on the two-tool offer at its fitted value. If it is lower, the three-tool offer gets its own value by the same rule (one more case, recomputed by the same unit test), and `validation/v04.sh` must pass with it. The threshold decides only whether a call is made; which tool is named is the model's own output.

### What it returns

One line of JSON written with `ToolJSON.dumps` (the `", "` and `": "` spacing of the examples), through the existing tool-result path. The error line goes out as result kind `error`; the model sees the same text either way.

| Case | Return |
|---|---|
| Web has a useful match | `{"source": "web", "results": [{"title": "...", "text": "..."}]}` |
| Web works, no useful match | `{"source": "web", "results": []}` |
| Web unreachable, packs have a match | `{"source": "offline", "results": [{"title": "...", "text": "..."}]}` |
| Web unreachable, packs have no match | `{"source": "offline", "results": []}` |
| No web answer, and no pack installed or the pack search throws an error | `{"error": "web search unavailable, no offline knowledge available"}` |

- 1 to 3 results, best first. Only `title` and `text`.
- `text` is one passage of about 20 to 55 words, copied as it is. Nothing is cut out of a sentence or reworded, and the app does not add years of its own.
- **The year, and its limit.** A year the source gives in the same passage as the fact ("As of 2025, ...") stays. A year the source gives a few sentences away is not in the result. On the web, all 6 changing-fact questions measured kept the year in the answering text (section 3). A pack passage is returned as it is stored, so the same holds offline. A K01 test sends a result whose text starts "As of 2025, ..." through the tool and finds it unchanged in the JSON.
- A result that does not pass the minimum score is never sent (web: section 3; packs: section 7). Fewer than 3, or none, is a normal outcome.
- No pack names, scores or download hints.
- The task allows "any short, true message". The example's "no connection" is not used because it would be untrue when the phone is online and no key is set. The task's fifth case also names a broken search: that is a pack search that throws (a database error), not a missing search model, which cannot happen (section 6).

### Order

1. If the phone knows it is offline (`NetworkGate.shared.isOffline`) or no key is set, skip the web. With no key the answer comes from the packs and says `offline`, also when the phone is online.
2. Otherwise ask Brave. HTTP 200 with a readable body is "web works": return `web`, with results or an empty list. This does **not** fall through to the packs.
3. Anything else is "web unreachable": timeout, no route, any status other than 200 (bad key, used-up quota, plan errors, server errors), an unreadable body, or a response whose passages cannot be scored because an embedding call throws. Search the packs.
4. No pack installed, or the pack store throws a database error: the error line. The tool has no case for the search model.

---

## 3. Web source: Brave

`Volocal/Knowledge/BraveSearch.swift`: one request, one parser, one shaping function.

**The request.** Brave's LLM Context endpoint: `GET https://api.search.brave.com/res/v1/llm/context` with `q`, `context_threshold_mode=strict` and `maximum_number_of_urls=3`, and the key in the `X-Subscription-Token` header. The response lists pages (`grounding.generic[]`), each with `url`, `title` and `snippets[]`.

**Shaping a response into results.** For each returned page, in Brave's order, up to 3:

1. Drop snippets that are JSON or table data (Brave's docs: a snippet "may contain plain text OR JSON-serialized structured data").
2. Split the rest into passages with the splitter the packs use (section 5). A passage under 20 or over 55 words is dropped, as a pack passage of that size is never returned.
3. Take the passage that holds the most of the query's words (the word rule memory search uses, `SearchQuery.terms`). A page whose best passage holds none is dropped. No model is used for this step.
4. Embed the passages taken (3 at most) with the shared search model, as stored text, and the query as memory search embeds a query. A result whose closeness to the query is under the web cut is dropped. The rest are sent closest first.
5. `title` is the page title Brave returns.

If nothing is left: `{"source": "web", "results": []}`.

Step 4 is how the task's "never send weak matches" and "best first" are met on the web. Brave returns pages for every question, and its page order is not best first (both measured below).

**Measured, 2026-12-25.** 60 real questions through the endpoint, each response shaped by the steps above. Set 1 (30): 20 plain facts, 6 facts that change, 4 about things that do not exist. Set 2 (30 new questions, used only to check the cut): 20 plain facts, 5 about things that do not exist, 5 about a real subject asking a fact nobody records. So 46 questions have an answer and 14 have none. All 60 requests answered with status 200.

| | Result |
|---|---|
| Answer in result 1 (46 questions) | 41 |
| Answer in results 1 to 3 (46) | 43 |
| Empty list, thing does not exist (9) | 9 |
| Empty list, real subject, fact not recorded (5) | 4 |
| Year in the answering text (6 changing facts) | 6 |
| Answer somewhere in Brave's response (46) | 46 |
| Pages returned for the 14 questions with no answer | 3 every time |
| Snippets that are JSON or table data, dropped | 85 of 2,273 |
| Passages per response, middle | 113 (set 1), 136 (set 2) |
| Passages under 20 words, dropped | 760 of 7,354 |
| Passages over 55 words, dropped | 138 of 7,354 |
| Passages embedded per call | 2 or 3 |
| Words per result text (lowest / middle / highest) | 20 / 29 / 53 (set 1), 20 / 33 / 47 (set 2) |
| Response size | 12 to 39 KB; middle 25 KB (set 1), 29 KB (set 2) |
| Time to answer from the Mac | 0.49 to 1.0 s; middle 0.78 s |

What the numbers say:

- **Brave's filter does not produce "no useful match".** With `context_threshold_mode=strict` it still returned 3 pages for every question that has no answer. Without a cut in the app, all 14 got results.
- **Brave's page order is not best first.** In Brave's order, with no cut, the answer was in result 1 for 34 of 46 questions. Ordered by closeness it is 42 (41 with the cut).
- **The web cut is 0.76.** On set 1, which chose it: the closest result for a question with no answer scored 0.744, and the lowest score of a result that a question's answer depends on was 0.766. Any cut between the two empties all 4 and loses no answer. On set 2, which played no part in choosing it: all 5 questions about things that do not exist came back empty; 1 of the 5 missing-fact questions got a result (its closeness is 0.7600 after rounding to four places, at the cut); and 1 of 20 answers was lost to the cut (closeness 0.753). On all 60 questions, 0.75 keeps one more answer (44 of 46) with the same empty lists, and 0.77 empties all 14 and keeps two fewer (41 of 46). 0.76 was fixed before set 2 was fetched and is kept. The margin is thin and rests on 60 questions.
- **A wider rule was measured and is not taken.** Per page, the 5 passages with the most query words are all embedded and the closest is taken. At its best cut (0.78): 41 of 46 answers first, 44 of 46 in results 1 to 3, 13 of 14 empty lists. One more answer in results 1 to 3, the same empty lists, and up to 15 passages embedded per call instead of 3.
- **Web Search, the task's other endpoint,** was run on the same 60 questions in a first run the same day, shaped by the same steps without the 20-word floor: answer in result 1 for 39 of 46, in results 1 to 3 for 43, 13 of 14 empty lists, and a response of about 100 KB. LLM Context in that same first run, under that same rule: 41, 43 and 14 of 14, at about 27 KB (`first-run-cuts-set*.json`). Brave's responses differ from one fetch to the next: the later fetch that the table above rests on gives 39, 42 and 13 of 14 under that rule.

**Where the numbers are.** The web cut is kept in `docs/ai/evidence/K01/calibration.json` (the cut, the search model's name and version, and the counts above), and the app reads it from that bundled file, as the pack cut is read (section 7). `docs/ai/evidence/K01/brave-compare/` holds the questions (`questions-set1.json`, `questions-set2.json`), the numbers per question and per result (`llm-context-set1.json`, `llm-context-set2.json`: closeness, word counts, whether the answer and a year are in the text), the time and size of each request (`llm-context-meta-set*.json`), the first run of both endpoints (`first-run-*.json`), and the scripts (`fetch.py`, `score.py`, `table.py`, `splitter.py`). Brave's responses themselves are kept on the Mac in `temp/brave-compare/raw-set1/` and `raw-set2/`, a directory git ignores. `table.py` prints every count above from the committed numbers; `score.py` rebuilds the numbers from the kept responses. The scripts and the live steps of `k01.sh` and `k05.sh` read the key from `~/.config/tdsk` (the entry whose name contains `BRAVE` in a file's `env:` block) and never write it to a file in the repo.

**From Brave's documentation, read 2026-12-25:**

| | LLM Context |
|---|---|
| Price | $5 per 1,000 requests |
| Free use | about $5 of credit a month (about 1,000 requests); a payment card is required |
| Text returned | chunks of the page chosen for the query; length not documented |
| Relevance filter | `strict` / `balanced` / `lenient` / `disabled` |
| Speed, Brave's own figure | under 600 ms for 9 requests in 10 |

Sources: [LLM Context](https://api-dashboard.search.brave.com/documentation/services/llm-context) and its [reference](https://api-dashboard.search.brave.com/api-reference/ai/llm_context/get), [pricing](https://api-dashboard.search.brave.com/documentation/pricing), [rate limiting](https://api-dashboard.search.brave.com/documentation/guides/rate-limiting), [speed figure](https://brave.com/blog/most-powerful-search-api-for-ai/).

**Timeout: 2 seconds** for the request to Brave. Brave states under 600 ms for 9 in 10; the 60 requests measured took 0.49 to 1.0 seconds from the Mac; a first connection on mobile data adds a few hundred ms. Past 2 seconds the packs answer sooner than more waiting would. One constant, not a setting. The embedding of step 4 runs after the response has arrived and is not inside the 2 seconds: one query and 2 or 3 passages. A query takes the iPhone 33 to 38 ms (section 6). A passage is longer than a query, and its time on the iPhone has not been measured.

**Network gate.** `NetworkGate` (`Volocal/App/NetworkGate.swift:6-11`) knows two kinds of traffic, `download` and `remote`. Web search becomes a third, `search`, with its message in `NetworkGateError` (`:19-25`), so it is counted and refused like the others: the gate is "the single door every app-initiated network use passes through" (`:33-36`). The tool checks `isOffline` first and makes no attempt offline, so the app's offline proof (`validation/x01.sh`, zero blocked attempts) stays clean.

---

## 4. The Brave key

| | User-supplied key (proposed) | Small server |
|---|---|---|
| How it works | The user creates a Brave account and pastes the key in Settings → Knowledge. Kept in the Keychain, sent only to Brave. | The app calls a small server (for example a Cloudflare Worker) that holds one key and forwards the request. |
| Who pays | The user. Brave's monthly credit covers about 1,000 searches. | The owner: $5 per 1,000 searches, for every user. |
| Works out of the box | No. Without a key the tool goes straight to the packs. | Yes. |
| Abuse | Not possible: each key is its user's own. | The server's address is in the app, so it needs its own protection (Apple's App Attest, which proves a request comes from the real app, and per-device limits), or anyone can spend the key. |
| To build | A key field and a Keychain entry. | A server, its deployment, its monitoring and the protection above. |

Proposed, and the only one this plan builds: the user-supplied key. No server and no cost to the owner.

---

## 5. Knowledge packs

### Topics

Source: English Wikipedia's Vital Articles lists (editors' ranked lists of the most important articles), full article text.

| Pack | Articles | Download | On the phone |
|---|---|---|---|
| **General** (level 3: the 999 most important articles of all fields) | 999 | 0.41 GB | 0.57 GB |
| People | 1,913 | 0.64 GB | 0.90 GB |
| History | 701 | 0.24 GB | 0.33 GB |
| Geography | 1,198 | 0.40 GB | 0.56 GB |
| Arts | 701 | 0.24 GB | 0.33 GB |
| Everyday life | 476 | 0.16 GB | 0.22 GB |
| Philosophy and religion | 442 | 0.15 GB | 0.21 GB |
| Society and social sciences | 941 | 0.32 GB | 0.44 GB |
| Biology and health sciences | 1,504 | 0.51 GB | 0.71 GB |
| Physical sciences | 1,109 | 0.37 GB | 0.52 GB |
| Mathematics | 300 | 0.10 GB | 0.14 GB |
| Technology | 726 | 0.24 GB | 0.34 GB |

- The 11 topics are the 11 sections of level 4 (10,011 articles).
- All sizes are **estimates** from two samples of 200 random articles each: level 4 articles average 194 passages (0.34 MB to download, 0.47 MB on the phone); level 3 articles are longer, 236 passages (0.41 MB and 0.57 MB). Topics will differ from the average, and the figures are rounded. The builder writes each pack's true sizes into the catalog; those are the ones that count and the ones the app shows.
- Level 3's articles are also in level 4. The builder leaves them out of the topic packs so nothing is stored twice; the topic rows above show whole sections, so the real topic packs are about 1,000 articles smaller in total.
- **General is offered at first launch**, not bundled (0.41 GB is too much inside the app). The first-launch screen gets one row, "Offline knowledge: General", with both sizes and a switch that starts on, so a new install can answer offline without a visit to Settings. It downloads in the background once the required models are on the phone, under the rules model downloads already follow (no rule about Wi-Fi or mobile data is added), and never holds up the first conversation. Anyone who skips it, or already has the app, finds it first in Settings → Knowledge.

### Size of 10,000 full articles

Measured on 200 random level 4 articles (plain text from Wikipedia's API, 2026-12-25): 6,110 words and 194 passages per article on average, 31.5 words per passage. So 10,000 articles are about 1.94 million passages.

| Part | Download | On the phone |
|---|---|---|
| Text | 387 MB | 387 MB |
| Keyword index | not downloaded; built at install | 225 MB (116 bytes per passage, measured) |
| Embeddings (384 float32 numbers = 1,536 bytes per passage) | 2.98 GB | 4.03 GB (2,077 bytes per row in the memory search's table, measured) |
| Article vectors, article rows and the lookup index on the vector rows | about 20 MB | about 50 MB (estimated, not measured) |
| **Total** | **about 3.4 GB** | **about 4.7 GB** |

Embeddings are about 86% of an installed pack. That follows from two fixed points: full article text, and the memory search's storage.

### Passages

- Whole sentences are added until the passage has at least 20 words; a sentence that would take it past 55 starts the next one.
- A single sentence longer than 55 words becomes a passage of its own.
- A passage left under 20 words (the next sentence would take it past 55, or the text ends) is joined to the passage before it when the two together stay at or under 55 words. Otherwise it stays as it is.
- A passage under 20 or over 55 words stays in the pack, so the article text is complete, but is never returned as a result.
- The same rule runs in the pack builder (Python) and on the phone (Swift, for web text). One fixture file of inputs and expected passages is checked by both.
- The article title is stored with every passage through its article row (title, source link, licence, revision id), and is what `title` returns.

### Pack file

One SQLite file per pack (`<id>.vkp`), not compressed: vectors do not compress and text is a tenth of the file.

| Table | Holds |
|---|---|
| `meta` | pack format version (1), pack id and title, model name (`bge-small-en-v1.5-q8_0`), model version (the hash of the model file), vector size (384), data date, article and passage counts |
| `articles` | title, source URL, licence, revision id, first and last passage number, the article's own vector (section 6) |
| `passages` | passage number, text, vector |

**Refused:** a pack whose format version, model name, model version or vector size differ from the app's own search model (`Volocal/Memory/EmbedderModel.swift:12-24`). The same four values are in the catalog, so a pack that would be refused is shown as not usable and cannot be downloaded.

### Catalog and hosting

- A public repo, `threadedstack/volocal-knowledge`. Pack files are **release assets**: files inside a repo are limited to 100 MiB, release assets go up to 2 GiB each and download without sign-in. The largest pack is about 0.64 GB. The repo's README carries the licence and credit below.
- `packs.json` in the repo lists each pack: id, title, article count, download size, installed size, checksum (sha256), the four values above, data date, URL. The app reads it when the Knowledge tab opens.
- Downloads go through the existing `ModelDownloader` (resume, checksum, free-space check, network gate). Today it refuses everything that is not a `.gguf` model file (`Volocal/Models/ModelFileStore.swift:19-25`, `Volocal/Models/ModelDownloader.swift:456-460`), so it gets a second kind of file, a pack: SQLite header instead of the model header, its own directory, never listed under Brain.
- Creating that repo and publishing Wikipedia-derived packs is a public act. It happens in item K03, after approval.

### Install and remove

- **Size before download**: each row shows download and installed size. The free-space check before download covers both plus a tenth (the pack file and its copy exist together during install).
- **Install** gives the pack a block of passage numbers and a block of article numbers after the last ones in use, records both in `packs` (with the pack's title, counts, sizes and data date), and copies the rows into `knowledge.sqlite` in batches: text and keyword entries into `search`, passage and article vectors into `vectors`, articles into `articles`. A passage's number is its row id in the keyword table, so the store reads the text of 3 results and deletes a pack's keyword entries by row id, with no scan. Then it deletes the pack file. Progress is shown. A pack is searched only once its `packs` row says `ready`; an install cut off by a kill is cleaned up at the next launch.
- **Remove** deletes the pack's text, keyword entries and passage vectors by its block of passage numbers, its article rows and article vectors by its block of article numbers, then its `packs` row. The freed space goes back to the phone (SQLite's incremental vacuum, a setting made when the file is created that lets freed pages be released without rewriting the file). From the first moment of removal the pack is no longer searched.
- Measured on the Mac: a keyword index of 2,017,340 rows was built in 19.6 s, about 100,000 rows a second (`docs/ai/evidence/K02/sample/timing.json`). The rows are the 38,795 passages of the 200-article sample put in 52 times, written with SQLite's journal and sync turned off, so the figure is a rough guide and no more. The largest pack is 371,000 passages. Install and remove have not been timed on the iPhone; K04's check installs and removes real packs and has to finish inside the project's 10-minute limit for one check.

### Credit and licence

Wikipedia text is CC BY-SA 4.0: give credit, link the licence, say the text was changed, and share under the same licence.

- Each article row keeps its source URL, licence and revision id.
- Settings → Knowledge → Credits: text from Wikipedia, the licence name with its link, "split into passages", the data date, and per pack a link to its article list in the packs repo.
- The packs repo states the same licence.
- The JSON given to the model carries no credit (only `title` and `text`).

### Pack builder (Mac)

`scripts/knowledge/build-pack.py`: reads a Vital Articles list, fetches each article's plain text and revision id from Wikipedia's API one request at a time (with a User-Agent that names the project, and waiting as long as Wikipedia asks when it answers "too many requests"), drops headings and the reference sections, splits the text, embeds the passages with `llama-embedding` and the settings `scripts/fixtures/recall-calibrate.py` uses for the memory calibration (same model file, on the CPU), and writes the pack file and its catalog entry. Passages get no prefix; only queries do, as in memory search. Measured speed: 120 passages a second, so General takes about 33 minutes and all packs about 5 hours of Mac time in the background.

### encyclopedia-2000

[sburton0/encyclopedia-2000](https://github.com/sburton0/encyclopedia-2000) is a desktop Wikipedia reader (JavaScript, Electron). Its offline library is a Kiwix library file (ZIM): the pages of a Wikipedia selection in one compressed file, downloaded through Kiwix's mirrors. Read 2026-12-25: `README.md`, `library.js`, `downloads.js`, `src/wiki.js`, `src/parts/download-category.js`.

Its licence is GPL-3.0-or-later and Volocal's is MIT, so its code cannot be copied in. It is also JavaScript, where the pack code here is Python (builder) and Swift (app). What can be taken is how it does things.

| What it has | Where | Use in this plan |
|---|---|---|
| Manners toward Wikipedia: few requests at a time, waiting as long as Wikipedia asks on "too many requests" (429) and "unavailable" (503), a User-Agent that names the app | `downloads.js:86-116`, `library.js:22` | **Used** in the pack builder. |
| Kiwix library files as the source of article text. Kiwix publishes the English Wikipedia as text only in a "top" selection (about 3.5 GB) and by topic (chemistry 138 MB, physics 321 MB, mathematics 404 MB, geography 615 MB, history 772 MB, medicine 1,048 MB and others; Kiwix's catalog, read 2026-12-25) | `library.js:21-31`, `zim-reader.js` | **Not as the phone's packs:** a library file holds no embeddings and the task asks for ready-made ones. Made on the phone at 33 ms or more a text (section 6), General's 236,000 passages alone would take over two hours. **A possible text source for the builder,** in place of 10,011 requests to Wikipedia: one download and one data date. **Not chosen:** its pages are HTML, which needs a text-cleaning step that the API's plain text does not, and the sizes in this plan were measured on the API's text. |
| Credit: every article names and links its source, CC BY-SA 4.0 | its `README.md`, "Content and licensing" | The same as the credits above. |

Nothing else in it is of use here: its download code does what `ModelDownloader` already does, its topics come from Wikipedia categories where this plan uses the Vital Articles sections, and offline it matches the start of titles only (`src/wiki.js:273-275`).

---

## 6. Offline search

### What is shared with memory search, and what is new

| Part | Status |
|---|---|
| The search model, its settings, the query prefix (`MemoryEmbedder`, `EmbedderModel`) | Shared as they are. Item K00 changes when the model is loaded and freed (below). |
| The store class (`TimelineStore`): opening, statements, transactions | Shared. Opened on a second file with a knowledge schema. |
| The `vectors` table and the `search` keyword table | Same columns and same keyword settings in both files (`Volocal/Memory/TimelineStore.swift:25-28, 33-34`). A test compares the columns of both. |
| Keyword branch and vector branch (`textCandidates`, `vectorCandidates`, `Volocal/Memory/TimelineSearch.swift:276-376`) | Shared, with added parameters. Both branches: which `kind` of row (today fixed to `'turn'`, `:311`, `:329`). The keyword branch: a limit. The vector branch: "only these row ranges" on its `seq` column (today the code can only exclude ranges, `:271-273`), served by the new index on `vectors(kind, seq)`. The keyword list's top 200 are narrowed to the candidate articles in Swift, by passage number. The defaults leave memory search's SQL as it is, and its existing tests must pass untouched. |
| Query words (`SearchQuery`), rank fusion (`TimelineSearch.fuse`) | Shared as they are. |
| `packs` and `articles` tables; an index on `vectors(kind, seq)` | **New**, in the knowledge file only. |
| The article stage (below) and one vector per article | **New.** It calls the shared branches; memory search has no such stage. |
| Turning ranked rows into results (title, passage, cut) | **New**; memory search's version returns conversation turns. |

Why a second file and not the timeline file: pack passages in the timeline's keyword table would change the word statistics memory search ranks with and slow it down, and the timeline file is part of the device backup (gigabytes of Wikipedia do not belong there). `knowledge.sqlite` gets its own `knowledge/` directory, excluded from backup; `TimelineStore` marks its directory as backed up today (`:114-122`), so that becomes an option, as does the vacuum setting of section 5. The store's `erase()` is never called on this file.

Why one knowledge file and not one per pack: one keyword index gives scores that compare across packs, which "merged into one ranked list" needs.

### The search model is always on the phone and always loaded

`knowledge_search` has no path for a missing or unloaded search model: the offline search embeds the query and goes on. Item K00 makes that true for the whole app.

It is not true on main today. The memory work built it otherwise, and its check asserts it:

| On main | Where |
|---|---|
| The file is fetched in the background after the three core models, one attempt per launch | `Volocal/Models/UnifiedModelManager.swift:94-99`, `Volocal/App/VolocalApp.swift:149` |
| The user can delete the file (Settings → Memory → Remove) | `Volocal/Settings/MemorySettingsView.swift:114-120`, `Volocal/Memory/EmbedderModel.swift:214` |
| It is loaded only in a break of the conversation, and only when there is room | `Volocal/Pipeline/IdleWork.swift:288-299`, `EmbedderModel.swift:145-162` |
| It is freed on a memory warning, in the background, before a chat model loads, and when memory is tight | `EmbedderModel.swift:85-90, 196-206`, `Volocal/LLM/LocalLlamaProvider.swift:332` |
| A search that finds it not loaded asks for a load and answers from keywords only; recall is skipped for that turn | `Volocal/Memory/MemoryEmbedder.swift:155-165`, `Volocal/Pipeline/VoicePipeline.swift:197-199`, `Volocal/Memory/TimelineSearch.swift:167` |
| The memory check asserts each of these | `validation/t02.sh`: `:54-70` (the model removed, an offline start without it), `:71-85` (fetched in the background, loaded in a break), `:145-153` (memory warning), `:179` (chat model load), `:210` (background), `:219-234` (Remove and Download in Settings) |
| The recall checks download and load the model when it is not there | `validation/t03.sh:68-73`, `validation/t03-remote.sh:56-61` |

What K00 changes:

- **Always on the phone.** The search model becomes the fourth required model (`Volocal/Models/ModelRegistry.swift:8-11`; `allModelsReady`, the first-launch screen and the download loop all go through that list). First launch downloads it with the other three, and the conversation screen does not open without it. The Search section of Settings → Memory goes (`Volocal/Settings/MemorySettingsView.swift:108-127`: the row with the model's state, Download, Remove, and the footer that says "Without it search uses the words alone."), with its texts (`:12`, `:14-20`) and the test that reads them (`VolocalTests/TimelineSearchTests.swift:413-425`): nothing is left in it to show or to do. The model's download is shown on the first-launch screen with the other three.
- **Always loaded.** It is loaded while the loading screen is up, ahead of the chat model (`Volocal/App/VolocalApp.swift:140-141`, before `pipeline.configure`), by one call that takes the place of `loadIfPossible()` (`EmbedderModel.swift:145`). The break job (`Volocal/Pipeline/IdleWork.swift:288-299`) and the harness command `embed_probe` (`Volocal/Debug/HarnessCommandsSearch.swift:96-100`) no longer load it, and `embed_dump` loses its "not loaded" error (`:277-279`). It is never freed: the four frees and the room test go, and with them the break job's two "freed under us" exits (`IdleWork.swift:318, 324`). The background download (`VolocalApp.swift:149`, `UnifiedModelManager.swift:94-99`) goes, because the file comes with the required models.
- **No "not loaded" path.** `embedQuery` (`Volocal/Memory/TimelineSearch.swift:78`, `Volocal/Memory/MemoryEmbedder.swift:155-165`) returns a vector or throws; it has no "not loaded" answer and no request for a load, so the request flag and its notification go (`MemoryEmbedder.swift:70-71, 248-250`) with their listener (`VoicePipeline.swift:197-199`). `wordPieces` (`TimelineSearch.swift:79-80`, `MemoryEmbedder.swift:212-220`), which answers nothing "when the model is not loaded", returns its value. The loaded flag that a search reads so as not to wait for a load goes (`MemoryEmbedder.swift:67-68, 132, 139, 156`), and its readers follow: `remember(_:)` (`TimelineSearch.swift:213-215`), the break job (`IdleWork.swift:318, 324`) and `embed_dump`. So do the protocol's comment (`TimelineSearch.swift:75`) and the two places that take a missing vector for "not loaded" (`:118-121`, `:188-191`). `TimelineSearch`'s "embedder not loaded" result goes (`:167`, named in the comments at `:145` and `Volocal/Memory/RecallBlock.swift:105`), with the two unit tests of the not-loaded case (`VolocalTests/RecallTests.swift:519-526`, `VolocalTests/TimelineSearchTests.swift:204-208`, its first half). The test stand-ins follow the new signature (`TimelineSearchTests.swift:23-28`, `RecallTests.swift:31-42, 175-179`, `VolocalTests/MemoryToolTests.swift:227-231`, `VolocalTests/WordPieceTests.swift:20-24`).
- **What stays.** When an embedding call itself throws, memory search does what it does today when the call fails: a search answers from keywords alone and recall is skipped for that turn, and the memory tool then answers from the plain search (`Volocal/Pipeline/VoicePipeline+MemoryTool.swift:36-43`). A row that has no vector yet is still found by its words. A `TimelineSearch` built with no embedder at all (`TimelineSearch.swift:92`), which unit tests of the keyword branch use, is not touched. The comments that describe an absent model are corrected (`Volocal/Tools/MemoryTool.swift:15`, `VoicePipeline+MemoryTool.swift:32-33`, `VoicePipeline.swift:956`).
- **Memory.** A chat model is always fitted beside the search model (`Volocal/Models/ModelResolver.swift:55-56, 95-100` then counts it as held). The app sets 60 MB aside for it until it has measured a load (`EmbedderModel.swift:24`), and counts the measured figure after that (`:98`). The measured figure is the growth of the app's memory during the last load (`:52`), and it differs a great deal from load to load: in the 220 committed records that hold one it runs from under 0.1 MB to 75.9 MB, with 16.4 MB in the middle and 131 of the 220 between 13 and 31 MB. Two records are above the 60 MB set aside (both 75.9 MB, `docs/ai/evidence/C03/ov-state.json` and `01-wait.json`). With K00 that no longer matters to a fit: the search model stays loaded, so the footprint the fit starts from already holds it, and `ModelResolver` stops subtracting it (`:56`).
- **The checks.** The steps of `validation/t02.sh` listed above assert the old behaviour. They are rewritten to assert the new one: the model is loaded after launch, after a memory warning, after the background and after a chat model load, and every search uses vectors. The step that drives Remove and Download in Settings (`:219-234`) goes with those controls. `validation/t03.sh` and `validation/t03-remote.sh` lose their download-and-load step. Of the harness actions (`HarnessCommandsSearch.swift:184-193`), `download`, `remove`, `release` and `load` go; `state`, `start` and `memoryWarning` stay. `validation/x01.sh:53, 60` (the offline start) reads the required-models state, which then counts four models (`Volocal/Debug/HarnessCommands.swift:100-108`); its steps do not change. `validation/f08.sh:129-133` (the first-launch screen in landscape, where the download button must scroll into view) runs again with its expectations unchanged: the screen has one more row. The regenerated control list has one more retry control (`VolocalTests/UIRegistryCompletenessTests.swift:56, 243`). `VolocalTests/WordPieceTests.swift:10-14` no longer loads and frees the model: it is loaded when the test runs.
- **The spec text.** Every place that describes a missing, removable or freed search model is corrected: `docs/ai/context-plan.md` section 4.9 (`:644-664`) and lines 526, 549, 580, 673-674, 846, 1100, 1489-1490 and 1525-1526, and `docs/ai/initial-spec.md:224, 225, 227`.

These are the memory work's files and checks. They are on the file list (section 10) because the feature rests on them.

### Why an article stage

The shared scan reads every vector: 72 ms for 56,022 vectors, measured on the iPhone. General alone (236,000 passages) would be about 0.3 seconds; every pack (about 2 million) about 2.5 seconds, and several times that right after launch. So the scan is pointed at the passages of a few candidate articles. One way of searching is used at every size.

### How a search runs

1. **Keyword list.** The shared keyword branch over all installed passages, best first, top 200.
2. **Candidate articles.** Two orders of articles are merged with the shared rank fusion: the order in which articles first appear in the keyword list, and the order by closeness of the query vector to **one vector per article**. The top 10 articles go on. The article vector is the normalised average of the article's passage vectors, made by the pack builder and stored in the same `vectors` table (`kind = 'article'`). Finding the closest articles is the shared scan, over about 10,000 rows when every pack is installed.
3. **Vector list.** The shared scan over the passages of those 10 articles only (about 2,000 to 5,000 rows).
4. **One ranked list.** The shared `fuse(keyword list, vector list)`, both limited to those articles. The top 3 that pass the minimum score (section 7) and are not over 55 words are returned.

Steps 1 and 2 are how the best articles for a query are found; steps 3 and 4 find the passage inside them. The embedding search reaches every installed pack through the article vectors, and the keyword search through the one index.

### Measured (Mac, 2026-12-25)

200 full level 4 articles (38,795 passages), embedded with the memory search's model file (hash checked). 40 questions whose answer is in one known passage (20 in an article's intro, 20 in its body) and 20 with no answer in the sample. Half the questions are worded as a person asks, half as the short queries a small model writes.

| Method | Answer is result 1 | Answer in results 1 to 3 | Right article among the candidates |
|---|---|---|---|
| The shared search as it is: scan of every passage, fused with keywords | 28 of 40 | 31 of 40 | not applicable |
| With the article stage, 3 / 5 / 10 / 20 candidate articles | 28 of 40 | 31 of 40 | 40 of 40 |
| Keyword search alone | 20 of 40 | 29 of 40 | |
| Vector search alone (scan of every passage) | 30 of 40 | 34 of 40 | |

- **With the candidates picked by the fused order of step 2, the article stage gave the same results as the shared search without it**, at 3, 5, 10 and 20 candidate articles, and the right article was always among them. It is there for speed only; it does not change what is found.
- The two kinds of article vector tried (title plus intro embedded, or the average of the passage vectors) gave the same results in the fused order. Used alone, without the keyword order, each missed the right article once at 3 candidates (39 of 40, with 27 of 40 answers first) and equalled the fused order from 5 candidates on. The average needs no extra embedding, so it is the choice.
- **On this sample the vector search alone did a little better than the hybrid** (34 against 31). The task asks for hybrid, and the keyword branch is also what finds candidate articles, so hybrid stays. 40 questions are too few to call the difference real.
- Keyword search over 2,017,340 rows on the Mac (the 200-article sample put in 52 times): 46 ms typical, 115 ms for the slowest 1 in 20, 143 ms worst (`sample/timing.json`, top 200).

The scripts, the 60 questions and the result tables of this sample are in `docs/ai/evidence/K02/sample/`.

**What this does not show.** 200 articles are not 10,000: finding the right article gets harder as packs are added. The sample's passages were cut by an earlier splitter that also cut a sentence over 55 words at a comma, which section 5's rule does not do. And every time above is a Mac time except the two phone figures quoted. K02 fits the cut on the real General pack plus one topic pack, on the iPhone, with the app's own search (section 7).

### Time per search on the iPhone

| Step | Time | Where the figure comes from |
|---|---|---|
| Query embedding | 33 to 38 ms | seven memory searches on the iPhone with Qwen3.5-2B loaded (`docs/ai/evidence/T02/05-name.json` to `08-query.json`) |
| Article scan (10,000 vectors) and passage scan (up to 5,000) | about 20 ms | worked out from 72 ms per 56,022 vectors, measured on the iPhone |
| Keyword search | not timed on the iPhone | 46 to 143 ms on the Mac at 2 million rows (the sample put in 52 times) |

### How it is tested

- **Unit (Simulator):** a small fixture pack and a fake embedder: order of results, the article stage, fusion, the cut, passage number blocks after install and remove. Two fixture packs installed together give one ranked list that holds a fact of each; with one removed, the other still answers.
- **iPhone:** the fixture pack with the real model. A unit test embeds the stored text of a few fixture passages on the phone, and each one's closest vector in the fixture pack is that passage's own (which shows the phone's vectors agree with the pack's). In the check, each fixture question has the passage that holds its answer among its results, and questions on uncovered subjects return an empty list.
- **Quality (iPhone, real packs):** the question set of section 7, run through the app's own search, gives the cut and with it the share of answers found in result 1 and in results 1 to 3 and the share of unanswerable questions that come back empty. They are written into `docs/ai/evidence/K02/calibration.json` as the record of how good the search is; only the cut is used by the app, and the shares gate nothing.

### The embedding model

| | |
|---|---|
| Model | `bge-small-en-v1.5`, 33.4 million parameters, 384 numbers per vector, MIT licence. The one memory search uses. |
| File | 8-bit GGUF, 36.8 MB, already downloaded by the app for memory search; a required download with K00 |
| Memory on the iPhone | The app measures how much its memory grows when the model loads. In 220 committed records that runs from under 0.1 MB to 75.9 MB; the middle is 16.4 MB and 131 of the 220 are between 13 and 31 MB. The app sets 60 MB aside for it until it has measured a load (`EmbedderModel.swift:24`) |
| Speed on the iPhone | query embedding 33 to 38 ms, on the CPU with 2 threads, in seven memory searches (`docs/ai/evidence/T02/05-name.json` to `08-query.json`) |
| With Qwen loaded | The query times (`docs/ai/evidence/T02/05-name.json` to `08-query.json`) were measured with Qwen3.5-2B (Q4_K_S) as the chat model; the same run's state record names it (`docs/ai/evidence/T02/01-state.json`). So were these two memory figures: 17.3 MB (`docs/ai/evidence/T02/01-state.json`) and 75.9 MB (`docs/ai/evidence/C03/ov-state.json`). |

---

## 7. The minimum score

**What is scored.** Each result's closeness to the query, the number the shared fusion carries for every row the vector branch scanned (`Fused.cosine`). Here that is every row of the list: it holds only passages of the candidate articles, and all of those are scanned. A result is sent only if its own closeness is at or above the cut; results 2 and 3 are judged alone and never fill space.

**Why not memory recall's own rule.** Memory search has a rule for when a recalled row is good enough (`Volocal/Memory/RecallGate.swift`: the size of the largest drop in the corrected scores). It was tried on the same sample with the same formula. A cut that rejects every uncovered-subject question keeps 21 of 28 right answers with it, against 28 of 28 with plain closeness (`sample/gate_test.txt`). So the fitted number is a plain closeness, kept in a calibration file of the same form as memory recall's.

**What the sample shows.** Closeness of the top result for 48 of the 60 questions of section 6 (lowest / middle / highest). The other 12 are answerable questions whose top result was the wrong passage (0.670 / 0.782 / 0.826):

| Group | Closeness |
|---|---|
| Right passage on top (28 questions) | 0.676 / 0.792 / 0.886 |
| Subject not in the packs at all (10) | 0.413 / 0.575 / 0.662 |
| Subject is in the packs, the asked fact is not (10) | 0.615 / 0.721 / 0.773 |

- **A question about something the packs do not hold was rejected every time**: each scored below every right answer. The gap is small (0.662 against 0.676) and rests on 10 questions, and the cut was read off the same questions it is judged on. It is a result to confirm on real packs, not a guarantee.
- **A question about a subject the packs hold, asking a fact that is missing, cannot be rejected by score.** Five scores were tried (closeness, best closeness of the top 3, closeness against the average of the scanned passages, the fusion score, the share of query words in the passage). All overlap with right answers. A cut that stops all ten (0.773) also throws away 9 of the 28 right answers.

**The rule proposed.** The cut is the lowest value at which no question about an uncovered subject gets a result. About 0.67 on the sample. With it, on the sample: all 28 questions whose right passage was on top kept it; all 10 uncovered-subject questions return `results: []`; the 10 missing-fact questions return a passage about the right subject that does not hold the fact. For those the model has to do what it is trained to do with a result that does not answer: say it does not know.

The strict rule (no unanswerable question ever gets a result) is the same code with a higher number. On the sample it costs a third of the right answers, which is why it is not the proposal. The task's line "never send weak matches" argues for the strict rule; this is the one place where the plan weighs that against losing right answers, and the choice is a single number in the calibration file.

**How the real cut is fitted (item K02).**

- On the real General pack plus one topic pack, not on the sample.
- Question set `scripts/knowledge/questions.json`: 120 answerable (answer text and article recorded; half in article intros and half in bodies; half worded as a person asks and half as the short queries a small model writes), 40 on subjects in no pack, 40 on covered subjects with a missing fact. Each is checked by program against the pack text. The 60-question sample was too small to tell one-question differences from chance, hence 200.
- The cut is fitted from the app's own search on the iPhone, so there is no second implementation of the search. General and one topic pack are installed from pack files copied to the phone (`scripts/device.sh push`, as `validation/v06.sh:29` copies its pictures) by the store's own install. A harness command of debug builds (`knowledge_calibrate`) runs each question through the search of section 6 with the cut off and returns the top results with their closeness and passage numbers.
- `scripts/knowledge/calibrate.py` sends the questions, fits the cut by the rule above and writes `docs/ai/evidence/K02/calibration.json`: the cut, the model name and version, the pack format, the rows per question, and how many of each group are kept and rejected. A unit test recomputes the cut from the committed rows. The fitting is one run (copying about 0.5 GB of pack files, two installs, 200 searches). Its time on the iPhone has not been measured. The app reads the cut from that bundled file, as memory recall reads its own (`project.yml:43`).
- The rule always gives a cut.
- The cut belongs to one model and one pack format. A pack built with another is refused (section 5), so the cut never meets vectors it was not fitted on.

---

## 8. Settings → Knowledge

A new tab `knowledge` after `memory` (`Volocal/Settings/SettingsTab.swift:6`).

1. **Web search.** Brave key field (saved to the Keychain, shown masked, with Remove), and one status line: "On", or "No key: answers come from offline packs only".
2. **Packs.** General first, then the topics. Each row: title, article count, download and installed size, data date, and Download / progress with Cancel / Remove. A pack that does not match the app's search model is shown as not usable. Without a connection the catalog cannot be read: the list then shows the installed packs from the phone's own `packs` rows, each with Remove.
3. **Filter.** A text field above the list of packs. Typing narrows the list to the packs whose title contains the text; clearing it shows them all.
4. **Credits.** As in section 5.

Every control carries `.harnessControl(id:)`, as the project requires; the control list is regenerated.

---

## 9. Work items

Each item: code, adversarial review, `scripts/review.sh pass`, then its tests and its iPhone check, once. K00, K01, K02 and K03 start together, each in its own lane.

- K03's first step is the fixtures (the splitter's inputs and expected passages, and two fixture packs of a few articles each); K01's splitter test and K02's tests use them.
- K01 and K02 build on the embedder's calls as K00 leaves them. Each starts with its parts that do not touch the embedder (K01: the splitter, the Brave client, the tool's results, the stand-in server; K02: the store and its schema) and takes K00's merge before the parts that do.
- K00, K01 and K02 all change `Volocal/Memory/TimelineSearch.swift`, in different declarations (K00 and K01 the embedder's protocol and its uses, K02 the two search branches). K00 merges first; each later lane takes main first, as every lane does.
- K02's harness commands, its calibration and its iPhone check wait for K01's merge (the harness file and the tool) and for K03's General pack. K04 follows K00, K01, K02 and K03. K05 is last.

The harness command `knowledge_run` and the stand-in server `brave-stub.py` are test tools: the first runs the tool on the phone without a spoken turn, the second produces the answers Brave cannot be made to give on demand (a used-up quota, a server error, a slow reply).

### K00: the search model is always on the phone and always loaded

- **Files:** `Volocal/Models/ModelRegistry.swift`, `Volocal/Models/UnifiedModelManager.swift`, `Volocal/Models/OnboardingView.swift`, `Volocal/App/VolocalApp.swift` (M: the fourth required model, loaded before the conversation opens), `Volocal/Memory/EmbedderModel.swift` (M: the frees, the room test and `remove()` go), `Volocal/LLM/LocalLlamaProvider.swift` (M: line 332), `Volocal/Pipeline/IdleWork.swift` (M: loading is no longer work for a break), `Volocal/Models/ModelResolver.swift` (M: the search model counts as held), `Volocal/Memory/MemoryEmbedder.swift`, `Volocal/Memory/TimelineSearch.swift`, `Volocal/Memory/RecallBlock.swift`, `Volocal/Pipeline/VoicePipeline.swift` (M: the "not loaded" path goes), `Volocal/Tools/MemoryTool.swift`, `Volocal/Pipeline/VoicePipeline+MemoryTool.swift` (M: comments only), `Volocal/Settings/MemorySettingsView.swift` (M: the Search section goes), `Volocal/Debug/HarnessCommandsSearch.swift` (M: `download`, `remove`, `release` and `load` go, with the loading in `embed_probe` and the not-loaded error of `embed_dump`), `validation/t02.sh`, `validation/t03.sh`, `validation/t03-remote.sh` (M: the steps in section 6), `VolocalTests/TimelineSearchTests.swift` (M: lines 23-28, 204-208 and 413-433), `VolocalTests/RecallTests.swift` (M: lines 31-42, 175-179 and 519-526), `VolocalTests/MemoryToolTests.swift` (M: lines 227-231), `VolocalTests/WordPieceTests.swift` (M: lines 10-14, no load and free; lines 20-24, the changed signature), `VolocalTests/UIRegistryCompletenessTests.swift` (M: lines 111-115), `VolocalTests/Resources/control-manifest.json` (M: regenerated), `docs/ai/context-plan.md`, `docs/ai/initial-spec.md` (M: the lines in section 6).
- **Tests (Simulator):** the search model is among the required models; nothing frees it (memory warning, background, chat model load); a chat model is fitted beside it.
- **iPhone check (`validation/t02.sh`, the rewritten steps):** after launch, after a memory warning, after the background and after a chat model load the model is loaded and a memory search uses vectors. `validation/t03.sh` and `t03-remote.sh` run again, because their first step changes. `validation/f08.sh` and `validation/x01.sh` run again with their expectations unchanged.
- **Deps:** none.

### K01: the tool and the web source

- **Files:** `Volocal/Tools/KnowledgeTool.swift` (N: it takes its web source and its offline source as closures, as `MemoryTool` takes its own, `Volocal/Tools/MemoryTool.swift:12-26`), `Volocal/Knowledge/BraveSearch.swift` (N), `Volocal/Knowledge/PassageSplitter.swift` (N), `Volocal/App/NetworkGate.swift` (M: kind `search`), `Volocal/Memory/MemoryEmbedder.swift` and `Volocal/Memory/TimelineSearch.swift` (M: one call on the shared embedder that embeds a passage as stored text with a query's priority; the test stand-ins follow), `docs/ai/evidence/K01/calibration.json` (N: the web cut) and `project.yml` (M: bundle it), `Volocal/Debug/HarnessCommandsKnowledge.swift` (N: `knowledge_run {query}`; set the key; point the web address at the stand-in, debug builds only), `Volocal/Debug/HarnessCommands.swift` (M: wire), `scripts/knowledge/brave-stub.py` (N), `validation/k01.sh` (N), tests `VolocalTests/KnowledgeToolTests.swift`, `BraveSearchTests.swift`, `PassageSplitterTests.swift` (N), `VolocalTests/NetworkGateTests.swift` (M: `search` joins the kinds at line 7).
- **The measurement is done** (section 3); its questions, numbers and scripts are committed with this plan in `docs/ai/evidence/K01/brave-compare/`. This item writes the calibration file from them.
- **Tests (Simulator):** the rendered definition equals the literal; each of the five cases returns exactly its JSON, with the web and the packs faked; "web works, no match" never touches the packs; every unreachable cause reaches the packs, an embedding call that throws among them; the line is never truncated; two calls in one step give two results in call order; a result text that starts "As of 2025, ..." is in the JSON unchanged; request shape, parsing and shaping (unusable snippets dropped, passages under 20 or over 55 words dropped, sentences whole, at most 3); results come closest first and one under the cut is dropped, down to an empty `web` list; the cut is read from the bundled calibration file, and the file names the app's search model; the splitter fixture.
- **Test (iPhone, the real model, beside `WordPieceTests`):** the passage call gives the vector of the text as stored text (no query prefix), and it answers while idle work is stopped, where the stored-text call stops.
- **iPhone check (`validation/k01.sh`):** `knowledge_run` against the stand-in: a match, no match, and each unreachable cause (with no pack installed these end in the error line); a reply slower than the timeout falls back within it; with the network cut, no attempt is made. With a real key: one live question returns `web` with the answer first, and one question about a thing that does not exist returns an empty `web` list.
- **Deps:** K03's splitter fixture. K00: the search model is loaded and the embedder's calls have their new form.

### K02: offline search

- **Files:** `Volocal/Knowledge/KnowledgeStore.swift` (N: schema, copying a pack file's rows in and deleting them, articles, results), `Volocal/Knowledge/KnowledgeSearch.swift` (N: article stage, fusion, cut), `Volocal/Memory/TimelineSearch.swift` (M: the added parameters of section 6), `Volocal/Memory/TimelineStore.swift` (M: the two open options), `Volocal/Debug/HarnessCommandsKnowledge.swift` (M, after K01's merge: `knowledge_install {file}`, `knowledge_calibrate {questions}`, and the tool's offline source in `knowledge_run`), `scripts/knowledge/calibrate.py`, `questions.json` (N), `docs/ai/evidence/K02/calibration.json` (N, bundled), `project.yml` (M: bundle it), `validation/k02.sh` (N), tests `VolocalTests/KnowledgeSearchTests.swift`, `KnowledgeStoreTests.swift` (N).
- **The cut is fitted on the iPhone** from the app's own search (section 7), before the iPhone check.
- **Tests (Simulator):** both files have the same search-table columns; order of results, the article stage, fusion and the cut on the fixture pack with a fake embedder; nothing below the cut is returned; two fixture packs installed together give one ranked list that holds a fact of each, and with one removed the other still answers; the cut equals the value the rule gives on the committed rows; the existing memory search tests pass unchanged.
- **Test (iPhone, the real model):** the phone's embedding of the stored text of a few fixture passages is closest to each passage's own vector in the fixture pack.
- **iPhone check (`validation/k02.sh`):** the fixture pack with the real search model, the fitted cut and the chat model loaded: each fixture question has the passage that holds its answer among its results; uncovered questions return an empty list.
- **Deps:** K00. K01: the harness file and the tool. K03: the fixture packs for the tests, the General pack and one topic pack for the calibration and so for the iPhone check.

### K03: pack builder, packs, hosting

- **Files:** `scripts/knowledge/build-pack.py`, `vital-lists.py`, `test-splitter.py` (N), fixtures `VolocalTests/Resources/passage-fixture.json`, `knowledge-fixture.vkp`, `knowledge-fixture-b.vkp` (N: two small packs of a few articles each, on different subjects). Outside the repo: the public repo `threadedstack/volocal-knowledge` with `packs.json`, the release assets and the licence text.
- **Check (Mac, in the builder):** every pack opens; its counts match its `meta`; its hash matches the catalog; a sample of its vectors matches a fresh embedding; its passages follow the splitter fixture.
- **On the iPhone:** this item has no app code. Its packs are proven on the phone by K04's check, which downloads and installs them.
- **Deps:** none.

### K04: download, install, remove, the Settings screen

- **Files:** `Volocal/Knowledge/KnowledgePacks.swift` (N: catalog, download, starting install and remove in the store, state for the screen), `Volocal/Models/ModelDownloader.swift`, `Volocal/Models/ModelFileStore.swift` (M: the pack file kind), `Volocal/Settings/KnowledgeSettingsView.swift` (N), `Volocal/Settings/SettingsTab.swift`, `Volocal/Settings/SettingsRootView.swift` (M: the tab), `Volocal/Models/OnboardingView.swift`, `Volocal/Models/UnifiedModelManager.swift`, `Volocal/App/SettingsStore.swift` (M: the first-launch offer), `validation/k04.sh` (N), tests `VolocalTests/KnowledgePacksTests.swift`, `KnowledgeSettingsTests.swift` (N), `VolocalTests/SettingsShellTests.swift` (M: the tab list at line 8), `VolocalTests/Resources/control-manifest.json` (M: regenerated).
- **Tests (Simulator):** installing the fixture pack makes its facts searchable and removing it takes them away (no text, keyword or vector row left, file smaller); a pack with another model name, model version, vector size or format is refused; an install cut off is cleaned up; sizes are shown before download; the filter narrows the list of packs; the tab, its controls, the key field and the credits exist.
- **iPhone check (`validation/k04.sh`):** through the Knowledge tab's own controls (`ui_action`, `ui_set_text`), with no key set so that answers come from the packs: download and install General and Mathematics (the smallest topic pack) from the real host; `knowledge_run` answers one question from each; typing in the filter narrows the list on the screen; remove Mathematics, and its question returns an empty list while General's is still answered; remove General, and the space is returned. The whole check has to finish inside the project's 10-minute limit.
- **Deps:** K00 (the first-launch screen), K01 (`knowledge_run`), K02, K03.

### K05: registration, `look` then `knowledge_search`, and the whole thing on the iPhone

- **Files:** `Volocal/Pipeline/VoicePipeline.swift` (M: register the tool after `memoryTool`), `Volocal/Tools/LookTool.swift` (M: not `final`), `Volocal/Tools/NativeToolCalling.swift` (M: the threshold of the offer `search_memory` + `knowledge_search`), `VolocalTests/Resources/knowledge-phrases.json` (N), `docs/ai/evidence/K05/call-calibration.json` (N), `VolocalTests/Resources/vision/tortoise.png` (N: a public-domain photo from Wikimedia Commons for check 3; its source link and licence are recorded in `docs/ai/evidence/K05/`), `VolocalTests/KnowledgeCallThresholdTests.swift` (N), `VolocalTests/Resources/knowledge-tool-section.txt` (N) with its case in `VolocalTests/KnowledgeToolTests.swift` (M), `VolocalTests/ToolLoopTests.swift` (M: lines 407, 461 and 466), `validation/c03-budget.sh`, `validation/t04.sh`, `validation/t04-remote.sh` (M: the lines in section 12), `validation/k05.sh` (N), `docs/ai/initial-spec.md`, `docs/ai/context-plan.md`, `docs/ai/plan.md`, `docs/ai/gaps.md` (M: record the feature, as the project rules require for every decision, and correct the lines in section 12).
- **Order inside the item:** register and change `look`; measure the phrases on the phone and commit the table; set the constant from it; then review, tests and the iPhone check.
- **Tests (Simulator):** a `look` result does not end the tool rounds and the next pass offers the tools; the request a remote model gets on that pass carries the tools and nothing that forbids a call; after 3 rounds no tools are offered; the constant equals the value the rule gives on the committed table, and the condition for the three-tool offer holds on it; `threshold(for:)` gives it for `search_memory` + `knowledge_search` and gives the other offers what they have today; the tool section of the prompt equals the pinned file; the offered tools include `knowledge_search`.
- **iPhone check (`validation/k05.sh`):**
  0. Set up: the fixture pack is copied to the phone and installed (`knowledge_install`), and the key from `~/.config/tdsk` is set through the harness.
  1. A fact question the fixture pack covers returns `web` online (live Brave) and `offline` with results when the network is cut. A question no installed pack covers returns `{"source": "offline", "results": []}` with the network cut. The network is cut with the app's existing offline switch (`OfflineGuard`), which the project's offline proof uses. Airplane Mode itself is not part of the scripted check, because a script cannot switch it.
  2. One spoken fact question: the model calls `knowledge_search`, the result reaches it, and the reply says what the result says. The same turn is run once more with a remote model answering.
  3. The contract's check 4, with its own phrase: with a photo of a tortoise as the camera's source, ask "How long do these live?". Expect `look`, then `knowledge_search`, then one spoken reply. The same turn is run once more with a remote model answering, which is the pass whose request changes (section 2).
  4. The checks of section 12 run again: `c03-budget.sh`, `t04.sh`, `t04-remote.sh`, `v04.sh`, `v06.sh`.
- **Deps:** K01, K02, K04.

### Definition of done, mapped

| # | Done when | Proven by |
|---|---|---|
| 1 | Each of the five cases returns exactly the JSON shown, with a test for each | K01 tests (all five); on the iPhone K01 (web cases, error) and K02 (offline cases) |
| 2 | Online returns `web`; offline returns `offline` or an empty list | K05 |
| 3 | Installing a pack makes its facts searchable; removing takes them away | K02's two-pack test, K04 tests and iPhone check (two real packs) |
| 4 | Settings: install the packs, filter the list of packs | K04 |
| 5 | Existing tests pass; only approved files are touched | `scripts/test-changed.sh` for the tests. For the files: the reviewer of each item compares the lane's `git diff --name-only` with section 10, and a file that is not on the list fails the review. The existing tests and checks that K00 and K05 change are named one by one (sections 6 and 12) |

---

## 10. Proposed file list

**New**

- `Volocal/Tools/KnowledgeTool.swift`
- `Volocal/Knowledge/KnowledgeStore.swift`, `KnowledgeSearch.swift`, `KnowledgePacks.swift`, `PassageSplitter.swift`, `BraveSearch.swift`
- `Volocal/Settings/KnowledgeSettingsView.swift`
- `Volocal/Debug/HarnessCommandsKnowledge.swift`
- `VolocalTests/KnowledgeToolTests.swift`, `KnowledgeSearchTests.swift`, `KnowledgeStoreTests.swift`, `KnowledgePacksTests.swift`, `KnowledgeSettingsTests.swift`, `BraveSearchTests.swift`, `PassageSplitterTests.swift`, `KnowledgeCallThresholdTests.swift`
- `VolocalTests/Resources/knowledge-fixture.vkp`, `knowledge-fixture-b.vkp`, `passage-fixture.json`, `knowledge-phrases.json`, `knowledge-tool-section.txt`, `vision/tortoise.png`
- `scripts/knowledge/build-pack.py`, `vital-lists.py`, `test-splitter.py`, `calibrate.py`, `questions.json`, `brave-stub.py`
- `validation/k01.sh`, `k02.sh`, `k04.sh`, `k05.sh`, and their pass records under `validation/passes/`
- `docs/ai/evidence/K01/`, `K02/`, `K04/`, `K05/`

**Changed**

| File | Change |
|---|---|
| `Volocal/Pipeline/VoicePipeline.swift` | register the tool; K00: the load-request listener goes |
| `Volocal/Tools/LookTool.swift` | K05: `look` is not `final` (section 2) |
| `Volocal/Tools/NativeToolCalling.swift` | K05: the call threshold of the offer `search_memory` + `knowledge_search` |
| `VolocalTests/ToolLoopTests.swift`, `validation/c03-budget.sh`, `validation/t04.sh`, `validation/t04-remote.sh` | K05: the lines in section 12 |
| `Volocal/Memory/TimelineSearch.swift` | the added parameters on the two search branches (section 6); defaults keep memory search as it is. K00: the "embedder not loaded" result goes. K01: the passage call on the embedder's protocol |
| `Volocal/Memory/TimelineStore.swift` | two options when a file is opened: excluded from backup, incremental vacuum |
| `Volocal/App/NetworkGate.swift`, `VolocalTests/NetworkGateTests.swift` | network kind `search` and its message; the gate's test loops over it too |
| `Volocal/Models/ModelDownloader.swift`, `ModelFileStore.swift` | the pack file kind |
| `Volocal/Settings/SettingsTab.swift`, `SettingsRootView.swift` | the Knowledge tab |
| `Volocal/Models/OnboardingView.swift`, `UnifiedModelManager.swift`, `Volocal/App/SettingsStore.swift` | the first-launch offer of General; K00: the search model among the required models |
| `Volocal/Models/ModelRegistry.swift`, `Volocal/Memory/EmbedderModel.swift`, `Volocal/Memory/MemoryEmbedder.swift`, `Volocal/Memory/RecallBlock.swift`, `Volocal/LLM/LocalLlamaProvider.swift`, `Volocal/Pipeline/IdleWork.swift`, `Volocal/Models/ModelResolver.swift`, `Volocal/App/VolocalApp.swift`, `Volocal/Settings/MemorySettingsView.swift`, `Volocal/Debug/HarnessCommandsSearch.swift`, `Volocal/Tools/MemoryTool.swift`, `Volocal/Pipeline/VoicePipeline+MemoryTool.swift` | K00: the search model is required, loaded before the conversation opens and never freed (the last two: comments only). `MemoryEmbedder.swift` also gets K01's passage call |
| `validation/t02.sh`, `validation/t03.sh`, `validation/t03-remote.sh`, `VolocalTests/TimelineSearchTests.swift`, `VolocalTests/RecallTests.swift`, `VolocalTests/MemoryToolTests.swift`, `VolocalTests/WordPieceTests.swift`, `VolocalTests/UIRegistryCompletenessTests.swift`, `docs/ai/context-plan.md` | K00: the steps, cases and text that describe a missing or freed search model. K05: `context-plan.md:935` |
| `Volocal/Debug/HarnessCommands.swift` | wire the harness commands |
| `VolocalTests/SettingsShellTests.swift`, `VolocalTests/Resources/control-manifest.json` | the tab list and the regenerated control list |
| `project.yml`, `Volocal.xcodeproj/project.pbxproj` | bundle the two calibration files (web cut, pack cut); the project file is regenerated when files are added |
| `docs/ai/initial-spec.md`, `docs/ai/plan.md`, `docs/ai/gaps.md` | record the feature; K00: `initial-spec.md:224, 225, 227`; K05: `initial-spec.md:208-209, 230` |
| `docs/ai/knowledge-search-plan.md` | this plan |

**Outside the repo:** the public repo `threadedstack/volocal-knowledge`.

**Code and checks of other items on this list.** K00 changes the memory work's code and checks (section 6). K05 changes `look`, the call threshold and four existing checks and tests (section 12). Both are part of what approving this list approves.

---

## 11. Looked at and not chosen

| Option | Why not |
|---|---|
| A SQLite vector extension (the seven looked at are listed under this table) | Each would be a second vector store beside memory search's. On their own merits none is ahead either: see the list. |
| No article stage: the plain shared scan | Fine up to about one General pack (0.3 s); about 2.5 s with every pack. |
| Candidate articles from keywords only, no article vectors | Simpler, and equal on the sample. But then the vector search never looks beyond the articles keywords found, and the task asks for embedding search across all installed packs. |
| One SQLite file per pack | Install and remove would be instant, but each pack would have its own keyword index with scores that do not compare, so no single ranked list. |
| Intro-only packs | 20 times smaller, but the task asks for full article text. |
| Compressed pack files | Text is a tenth of a pack and vectors do not compress. |

**The SQLite vector extensions looked at** (their pages read 2026-12-25; not verified: how much each adds to the app's size, and whether libSQL and vec1 build for iOS):

| Extension | State | On the iPhone | How it searches |
|---|---|---|---|
| [sqlite-vec](https://github.com/asg017/sqlite-vec/releases) | v0.1.9 | no ready-made build; must be compiled into the app | scans every vector, the same work the app already does; its faster approximate search is alpha |
| [sqlite-vss](https://github.com/asg017/sqlite-vss) | no longer developed | none | a Faiss index that must fit in memory |
| [sqlite-vector](https://github.com/sqliteai/sqlite-vector) | 1.2.0 | a 380 KB framework, but it needs extension loading, which the system SQLite does not allow | scan only |
| [vectorlite](https://github.com/1yefuwang1/vectorlite) | beta | no iOS build | an index held in memory |
| [usearch](https://github.com/unum-cloud/usearch) | Swift package | yes | an index beside SQLite; no delete of single entries |
| [libSQL](https://turso.tech/blog/approximate-nearest-neighbor-search-with-diskann-in-libsql) | released | no Swift driver found | replaces the system SQLite altogether |
| [SQLite's vec1](https://sqlite.org/vec1/doc/trunk/doc/vec1intro.md) | v0.8 | one C file to compile in | approximate search, float32 only |

Of these sqlite-vec is the strongest candidate, and its exact search is the scan the app already has. So the best way to add embedding search to SQLite here is the one memory search uses: no extension.

---

## 12. What K05 changes in other items' code and checks

Found by reading the code, not by running it. K00 to K04 touch no prompt and no offer of tools, and are not held up by this list.

| Where | Today | With K05 |
|---|---|---|
| `Volocal/Tools/LookTool.swift:13, 18, 21` (comment `:5`) | `look` and both of its results are `final`: the tool rounds end | not `final` (section 2) |
| `VolocalTests/ToolLoopTests.swift:461, 466` | assert that a `look` result is `final` | assert that it is not |
| `VolocalTests/ToolLoopTests.swift:407` | the offered tools are `["search_memory", "echo"]` | `knowledge_search` is among them |
| `Volocal/Tools/NativeToolCalling.swift:40-53` | the memory tool alone has its measured threshold; the comment calls that offer "the app's normal state"; every other offer has 0.35 | one more case, for `search_memory` + `knowledge_search`, with its measured value; the comment corrected. The memory-only case and `VolocalTests/MemoryCallThresholdTests.swift` stay as they are |
| `validation/c03-budget.sh:146-171`, the case that fits a few turns into a prompt of 1,024 tokens | the reply setting is 250 (`:149`); the tool section parsed out of the prompt names `search_memory` alone (`:168-169`), and the comments at `:8` and `:150` say so | the tool section is longer by the `knowledge_search` definition, so the reply setting is lowered by that definition's token count (counted with the model's tokenizer) and the turns keep the room they have today; `:169` expects `["search_memory", "knowledge_search"]`; the two comments are corrected. The assertion that some turns fit and some do not (`:171`) is not changed |
| `validation/c03-budget.sh:186-195` (and its `# covers:` line, `:2`) | the tool section of the prompt equals `VolocalTests/Resources/memory-tool-section.txt`, the section with `search_memory` alone | equals `VolocalTests/Resources/knowledge-tool-section.txt`, the section with both definitions, pinned by a unit test the way `VolocalTests/MemoryToolTests.swift:604-610` pins the other. The old file and its test stay: they render the memory tool alone |
| `validation/t04.sh:134`, `validation/t04-remote.sh:116` | the enabled tools equal `["search_memory"]` | `["search_memory", "knowledge_search"]` |
| `validation/t04.sh:179-184` | takes its false-call phrase from the memory work's table at the memory-only threshold | takes it from K05's table at the threshold of the offer the turn has |
| The pass after a `look` result (`Volocal/LLM/LocalLlamaProvider.swift:1077-1084, 1123`, `Volocal/LLM/RemoteOpenAIProvider.swift:155-160`) | no tools on offer: the prompt ends in `[mood:`, the call opener is forbidden, and a remote request says not to call | tools on offer: the three changes of section 2. No line of either file changes |
| `docs/ai/initial-spec.md:208-209, 230`, `docs/ai/context-plan.md:935` | describe the threshold per offer, `look` ending the rounds, and the `[mood:` at the end of the prompt of the pass after it | corrected |

**Run again, expectations unchanged:**

- `validation/v04.sh` (its `look` turns, `:154-178`) and `validation/v06.sh` (`:75`). They ask what the picture alone answers and expect one spoken reply. With K05 the model may call a tool after the picture, so whether they still pass is known when they run.
- `validation/t04.sh:138` and `validation/t04-remote.sh:122`: "every call the model made is `search_memory`", for a memory question. The line stays as it is written. With two tools on offer it now also tests which tool the model names.

A failure of any of them blocks K05's merge: K05 is taken out of its batch and the cause is fixed in the app, where the call threshold is the part that bears on these turns. The prompt wording stays frozen. If the cause is the model's own choice of tool, which no app code decides, that is reported to the user with the turn's record.

**Not affected:**

- The prompt hashes of `c03-budget.sh` against `validation/c03-prompt-baseline.json`: the tool section is cut out before hashing, and the case with tools names its tool itself (`:139`).
- `VolocalTests/PromptUnchangedTests` and the checks that name their tools to the harness commands `tool_pass` and `tool_decide`.
- The mood instruction and its "call it first" lead (`VolocalTests/Resources/memory-tool-lead.txt`): a tool is on offer in every turn already.

**Prompt wording.** The definitions of the existing tools, the fixed text of the tool section and the mood instruction are not changed. The one new piece of prompt text is the `knowledge_search` definition, exactly as the task gives it. One prompt changes in form: the pass after a picture no longer ends in `[mood:` (section 2).
