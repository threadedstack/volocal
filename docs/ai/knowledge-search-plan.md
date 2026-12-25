# knowledge_search: spec and plan

Status: **draft for approval, nothing built.** Lane `ks` (worktree `../volocal-lanes/ks`, branch `lane/ks`, from main `e39bf385`).

Scope, from the task document: the `knowledge_search` tool and its registration, the Brave web search behind it, the offline search behind it, and knowledge packs (format, download, install, remove, the screen for them). Nothing else.

Words used below:

- **Passage**: 20 to 55 words of an article, whole sentences.
- **Vector**: the 384 numbers the search model turns a text into.
- **Closeness**: the cosine of two vectors, from 0 (unrelated) to 1 (same meaning). It is the number memory search already ranks by.
- **Rank fusion**: how memory search merges its keyword list and its vector list into one. Each list gives a row 1 / (60 + its place); the sums decide the order.

---

## 1. Decisions, and three things that are not settled

| Question | Decision |
|---|---|
| Brave key | **User-supplied key**, typed in Settings, kept in the Keychain. The small-server option and its tradeoffs are in section 4. |
| Brave endpoint | **LLM Context**, picked on 60 real questions through both endpoints (section 3). |
| Web timeout | **2 seconds** for the whole request, then offline search. A phone that knows it is offline skips the web with no wait. |
| Embedding model | The model memory search already loads (`bge-small-en-v1.5`, the same file, settings and query prefix). No second model. It is always on the phone and always loaded (section 6, item K00). |
| Embedding search in SQLite | The memory search's own way: vectors as float32 blobs in an ordinary table, scanned with Apple's Accelerate maths library. **No SQLite vector extension** (section 11 lists the ones looked at). |
| Where passages live | A second database file, `knowledge.sqlite`, opened by the same store class, with the same two search tables. |
| Hybrid search | The memory search's keyword branch, vector branch and rank fusion, reused. One stage is new: candidate articles are picked first and only their passages are scanned (section 6). |
| Packs | A **General** pack (999 articles) offered at first launch, plus **11 topic packs**. Full article text from Wikipedia's Vital Articles lists. |
| Hosting | Release assets of a public GitHub repo, with a small catalog file the app reads. |
| Settings | A new **Knowledge** tab: web key, the list of packs with a filter, credits. |

**Not settled:**

1. **Brave never says "no useful match"; the app has to.** Both endpoints returned 3 pages for every one of the 14 questions that have no answer, LLM Context's `strict` filter included. So a web result is sent only if it is close enough to the query, measured with the shared search model, as for the packs. The cut found on the first 30 questions (0.76) held on 30 new ones: all 14 unanswerable questions came back empty and no answer was lost to it (43 of 46 with the cut and without it). Its margin is small: 0.74 let two unanswerable questions through and 0.78 lost 2 answers. K01 bundles the number in a calibration file (section 3).
2. **The minimum score stops only one kind of unanswerable question.** Measured: a question on a subject the packs do not hold gets an empty list. A question about a subject the packs do hold, asking a fact that is not in the article, cannot be told apart from a good answer by any score tried. A cut strict enough to stop those threw away 9 of 28 right answers. The plan proposes the cut that keeps the right answers (section 7).
3. **The article stage is new code beside the shared search.** With every pack installed there are about 2 million passages, and the shared scan would take about 2.5 seconds per search. The task itself asks "how the best articles for a query are found". The stage uses the same model, the same table and the same scan, but memory search has no such stage today. Section 6 says exactly what is shared and what is new.

---

## 2. The tool

`Volocal/Tools/KnowledgeTool.swift`, a `Tool` like `LookTool`.

- `name = "knowledge_search"`, the description from the task document, one required string field `query` with no help text. `ToolJSON.openAIFunction` (`Volocal/Tools/Formats/ToolJSON.swift:349-358`) then renders the definition exactly as given. A test compares the rendered string with the literal, byte for byte.
- Always offered (`enabled` true, `needsNetwork` false), so it is on offer offline and `ToolLoop.execute` never refuses it. In the unit-test host it is registered but off unless a test turns it on, as `look` is there (`Volocal/Pipeline/VoicePipeline.swift:151-153`), so the existing tests that list the offered tools stay as they are.
- Not `final`: the model speaks after reading the result.
- No per-tool timeout. The only time limit is the web timeout inside the tool.
- `maxResultChars = Int.max`. The default (1500) would append "... (truncated)" and break the JSON. The tool bounds its own output: at most 3 results of one passage each.
- Registered in `VoicePipeline` next to `lookTool` (`Volocal/Pipeline/VoicePipeline.swift:150`). Nothing in this feature depends on the LLM mode: the tool, the web search, the packs and the Knowledge tab all run on the phone and are the same in local and in remote mode. The mode only decides which model reads the result, through the existing tool loop. Registration is the last step (item K05), because it puts a tool block into prompts that have none today (section 12, item 1).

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
- **The year, and its limit.** A year the source gives in the same passage as the fact ("As of 2025, ...") stays. A year the source gives a few sentences away is not in the result. On the web, 5 of the 6 changing-fact questions of the comparison kept the year in the answering text (section 3); K02 reports the same for the packs.
- A result that does not pass the minimum score is never sent (web: section 3; packs: section 7). Fewer than 3, or none, is a normal outcome.
- No pack names, scores or download hints.
- The task allows "any short, true message". The example's "no connection" is not used because it would be untrue when the phone is online and no key is set. The task's fifth case also names a broken search: that is a pack search that throws (a database error), not a missing search model, which cannot happen (section 6).

### Order

1. If the phone knows it is offline (`NetworkGate.shared.isOffline`) or no key is set, skip the web. With no key the answer comes from the packs and says `offline`, also when the phone is online.
2. Otherwise ask Brave. HTTP 200 with a readable body is "web works": return `web`, with results or an empty list. This does **not** fall through to the packs.
3. Anything else is "web unreachable": timeout, no route, any status other than 200 (bad key, used-up quota, plan errors, server errors), an unreadable body. Search the packs.
4. No pack installed, or the pack store throws a database error: the error line. The tool has no case for the search model.

---

## 3. Web source: Brave

`Volocal/Knowledge/BraveSearch.swift`: one request, one parser, one shaping function.

**The two candidates, exactly as the task names them:**

- A, LLM Context: `GET https://api.search.brave.com/res/v1/llm/context`, `q`, `context_threshold_mode=strict`, `maximum_number_of_urls=3`.
- B, Web Search: `GET https://api.search.brave.com/res/v1/web/search`, `q`, `text_decorations=false`, `extra_snippets=true`, reading `description` and `extra_snippets` of the first 3 results.

Both send the key in the `X-Subscription-Token` header.

**Shaping a response into results** (the same for both). For each returned page, in Brave's order, up to 3:

1. Drop text that is JSON or table data (Brave's docs: a snippet "may contain plain text OR JSON-serialized structured data").
2. Split the rest into passages with the splitter the packs use (section 5). A passage over 55 words is dropped, as for the packs.
3. Take the passage that holds the most of the query's words (the word rule memory search uses, `SearchQuery.terms`). A page whose best passage holds none is dropped. No model is used for this step.
4. Embed the passages taken (3 at most) with the shared search model, as stored text, and the query as memory search embeds a query. A result whose closeness to the query is under the web cut is dropped. The rest are sent closest first.
5. `title` is the page title Brave returns.

If nothing is left: `{"source": "web", "results": []}`.

**The comparison, run 2026-12-25.** 60 real questions through A and B, each answer shaped by the steps above. Set 1 (30): 20 plain facts, 6 facts that change, 4 about things that do not exist. Set 2 (30, new questions, used only to check the cut): 20 plain facts, 5 about things that do not exist, 5 about a real subject asking a fact nobody records. All 120 requests answered with status 200.

| | A, LLM Context | B, Web Search |
|---|---|---|
| Answer in result 1 (46 questions) | **41** | 39 |
| Answer in results 1 to 3 (46) | 43 | 43 |
| Empty list, thing does not exist (9) | 9 | 9 |
| Empty list, real subject, fact not recorded (5) | **5** | 4 |
| Year in the answering text (6 changing facts) | 5 | 5 |
| Answer somewhere in the raw response (set 1, 26) | 26 | 25 |
| Pages returned for the 14 unanswerable questions | 3 every time | 3 every time |
| Snippets that are JSON or table data | 84 of 2,508 (3.3%) | 0 of 856 |
| Passages to choose from per answer, set 1 | about 112 | about 22 |
| Words per result text, set 1 (lowest / middle / highest) | 5 / 29 / 53 | 8 / 23 / 53 |
| Response size, middle | 27 to 30 KB | 99 to 102 KB |
| Time to answer from the Mac, middle / slowest | about 0.8 s / 0.97 s | about 0.7 s / 1.07 s |

What the numbers say:

- **Brave's filter does not produce "no useful match".** With `context_threshold_mode=strict`, A still returned 3 pages for every unanswerable question. Without a cut in the app, both endpoints sent results for all 14 (0 empty lists).
- **Brave's page order is not "best first".** With the passage that holds the most query words and Brave's page order, the answer was in result 1 for 32 of 46 questions on A and 29 on B. Ordered by closeness from the search model it is 41 and 39. The same number gives the empty list, which is why step 4 exists.
- **The web cut is 0.76.** On set 1 it was the one value tried (0.60 to 0.84) that emptied all 4 unanswerable questions and lost no answer. On set 2, which played no part in choosing it, it emptied all 10 unanswerable questions and again lost no answer: the 3 questions missed are missed without a cut too. 0.74 let one unanswerable question through in each set; 0.78 lost 2 answers on set 1. The margin is small and rests on 60 questions.
- **A wider rule was measured and not taken.** Per page, the 5 passages with the most query words are all embedded and the closest is taken, with a cut of 0.78. On A it kept 45 of 46 answers against 43, all 6 years against 5, and the same 14 empty lists. It embeds up to 15 passages a call instead of 3. A query takes the iPhone about 35 ms to embed (section 6) and a passage is longer, so the rule taken adds roughly 0.3 seconds to a web answer and the wider one more than a second, for 2 more answers in 46. `k01.sh` reports the real figure for the rule taken.

**Recommendation: A, LLM Context.** The two are close. A puts the answer first slightly more often (41 against 39), emptied every unanswerable question where B let one through, and its response is a third of the size, which matters on mobile data. A's text also does not depend on the plan, where B's `extra_snippets` do. B has no unusable snippets (A's are dropped by step 1) and answered about 0.1 seconds sooner. The price is the same.

The web cut is kept in `docs/ai/evidence/K01/calibration.json` with the model name and version and the counts above, and the app reads it from that bundled file, as the pack cut is read (section 7). The questions and the scores are in `docs/ai/evidence/K01/brave-compare/`. Only scores are kept, not Brave's text (terms, below); the responses were deleted after scoring. The comparison script and the live steps of `k01.sh` and `k05.sh` read the key from `~/.config/tdsk` (the entry whose name contains `BRAVE` in a file's `env:` block) and never write it to a file in the repo.

**From Brave's documentation, read 2026-12-25:**

| | LLM Context | Web Search |
|---|---|---|
| Price | $5 per 1,000 requests | $5 per 1,000 requests |
| Free use | about $5 of credit a month (about 1,000 requests); a payment card is required | same |
| Text returned | chunks of the page chosen for the query; length not documented | `description`, plus up to 5 `extra_snippets` on plans that include them (on other plans the option is ignored without an error) |
| Relevance filter | `strict` / `balanced` / `lenient` / `disabled` | none |
| Speed, Brave's own figure | under 600 ms for 9 requests in 10 | not stated |

Sources: [LLM Context](https://api-dashboard.search.brave.com/documentation/services/llm-context) and its [reference](https://api-dashboard.search.brave.com/api-reference/ai/llm_context/get), [Web Search](https://api-dashboard.search.brave.com/documentation/services/web-search) and its [reference](https://api-dashboard.search.brave.com/api-reference/web/search/get), [pricing](https://api-dashboard.search.brave.com/documentation/pricing), [rate limiting](https://api-dashboard.search.brave.com/documentation/guides/rate-limiting), [terms of service](https://api-dashboard.search.brave.com/documentation/resources/terms-of-service), [speed figure](https://brave.com/blog/most-powerful-search-api-for-ai/).

**Storage terms.** Brave's terms: results may not be stored, cached or built into a database "other than transient storage required for operation" of the app, and may not be used to train or evaluate AI models. The tool keeps no cache and no log of result text. A result lives only on the phone, in the conversation like any other tool result, and goes when the app is removed. Results are not used for training.

**Timeout: 2 seconds** for the whole request. Brave states under 600 ms for 9 in 10; the 120 requests of the comparison took 0.34 to 1.07 seconds from the Mac; a first connection on mobile data adds a few hundred ms. Past 2 seconds the packs answer sooner than more waiting would. One constant, not a setting.

**Network gate.** `NetworkGate` (`Volocal/App/NetworkGate.swift:6-11`) knows two kinds of traffic, `download` and `remote`. Web search becomes a third, `search`, with its message in `NetworkGateError` (`:19-25`), so it is counted and refused like the others. The tool checks `isOffline` first and makes no attempt offline, so the app's offline proof (`validation/x01.sh`, zero blocked attempts) stays clean.

---

## 4. The Brave key

| | User-supplied key (recommended) | Small server |
|---|---|---|
| How it works | The user creates a Brave account and pastes the key in Settings → Knowledge. Kept in the Keychain, sent only to Brave. | The app calls a small server (for example a Cloudflare Worker) that holds one key and forwards the request. |
| Who pays | The user. Brave's monthly credit covers about 1,000 searches. | The owner: $5 per 1,000 searches, for every user. |
| Works out of the box | No. Without a key the tool goes straight to the packs. | Yes. |
| Privacy | Queries go from the phone to Brave only. | Queries pass through the server. |
| Abuse | Not possible: each key is its user's own. | The server's address is in the app, so it needs its own protection (Apple's App Attest, which proves a request comes from the real app, and per-device limits), or anyone can spend the key. |
| Brave's terms | Fits: one customer, one key. | Unclear. The key must not be shared and results not redistributed; Brave has not said a shared proxy is allowed. |
| To build | A key field and a Keychain entry. | A server, its deployment, its monitoring and the protection above. |

Recommended, and the only one this plan builds: the user-supplied key. No server, no cost to the owner, clearly inside the terms.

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
- **General is offered at first launch**, not bundled (0.41 GB is too much inside the app). The first-launch screen gets one row, "Offline knowledge: General", with both sizes and a switch that starts on. It downloads in the background once the required models are on the phone, under the rules model downloads already follow (no rule about Wi-Fi or mobile data is added), and never holds up the first conversation. Anyone who skips it, or already has the app, finds it first in Settings → Knowledge.

### Size of 10,000 full articles

Measured on 200 random level 4 articles (plain text from Wikipedia's API, 2026-12-25): 6,110 words and 194 passages per article on average, 31.5 words per passage. So 10,000 articles are about 1.94 million passages.

| Part | Download | On the phone |
|---|---|---|
| Text | 387 MB | 387 MB |
| Keyword index | not downloaded; built at install | 225 MB (116 bytes per passage, measured) |
| Embeddings (384 float32 numbers = 1,536 bytes per passage) | 2.98 GB | 4.03 GB (2,077 bytes per row in the memory search's table, measured) |
| Article vectors, article rows and the lookup index on the vector rows | about 20 MB | about 50 MB (estimated, not measured) |
| **Total** | **about 3.4 GB** | **about 4.7 GB** |

Embeddings are about 86% of an installed pack. That follows from two fixed points: full article text, and the memory search's storage. Smaller vectors are possible (section 11) but would change memory search too, so they are not in this plan.

### Passages

- Whole sentences are added until the passage has at least 20 words; a sentence that would take it past 55 starts the next one.
- A single sentence longer than 55 words becomes a passage of its own. It stays in the pack, so the article text is complete, but a passage over 55 words is never returned as a result. The builder reports how many there are per pack.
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
- **Install** gives the pack a block of passage numbers and a block of article numbers after the last ones in use, records both in `packs` (with the pack's title, counts, sizes and data date), and copies the rows into `knowledge.sqlite` in batches: text and keyword entries into `search`, passage and article vectors into `vectors`, articles into `articles`. A passage's number is its row id in the keyword table, so reading the text of 3 results and limiting a search to some articles are direct lookups, not scans. Then it deletes the pack file. Progress is shown. A pack is searched only once its `packs` row says `ready`; an install cut off by a kill is cleaned up at the next launch.
- **Remove** deletes the pack's text, keyword entries and passage vectors by its block of passage numbers, its article rows and article vectors by its block of article numbers, then its `packs` row. The freed space goes back to the phone (SQLite's incremental vacuum, a setting made when the file is created that lets freed pages be released without rewriting the file). From the first moment of removal the pack is no longer searched.
- Measured on the Mac for 500,000 passages: copy 3.5 s, keyword index 8.5 s, delete 8.7 s. The largest pack is 371,000 passages. There are no phone figures yet; item K04 measures install and remove on the iPhone.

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
| Free-space check before a download, with room to spare | `library.js:498-541` | Already in the plan, through `ModelDownloader`. |
| Download in pieces that resumes, checks each piece and moves between mirrors | `library.js:479-660` | Not needed: `ModelDownloader` already resumes and checks the file's hash, and the packs have one host. |
| Kiwix library files as the source of article text. Kiwix publishes the English Wikipedia as text only in a "top" selection (about 3.5 GB) and by topic (chemistry 138 MB, physics 321 MB, mathematics 404 MB, geography 615 MB, history 772 MB, medicine 1,048 MB and others; Kiwix's catalog, read 2026-12-25) | `library.js:21-31`, `zim-reader.js` | **Not as the phone's packs:** a library file holds no embeddings and the task asks for ready-made ones. Made on the phone at about 35 ms a text, General's 236,000 passages alone would take over two hours. **A possible text source for the builder,** in place of 10,011 requests to Wikipedia: one download and one data date. **Not chosen:** its pages are HTML, which needs a text-cleaning step that the API's plain text does not, and the sizes in this plan were measured on the API's text. |
| A topic from a Wikipedia category: every article in it, ranked by page views of the last 30 days | `src/wiki.js:292-311`, `src/parts/download-category.js:73` | Not used: the topics are the Vital Articles sections, which editors have already ranked. |
| Offline search | `src/wiki.js:273-275` | Nothing to take: offline it matches the start of titles only. It has no full-text or embedding search. |
| Credit: every article names and links its source, CC BY-SA 4.0 | its `README.md`, "Content and licensing" | The same as the credits above. |

---

## 6. Offline search

### What is shared with memory search, and what is new

| Part | Status |
|---|---|
| The search model, its settings, the query prefix (`MemoryEmbedder`, `EmbedderModel`) | Shared as they are. Item K00 changes when the model is loaded and freed (below). |
| The store class (`TimelineStore`): opening, statements, transactions | Shared. Opened on a second file with a knowledge schema. |
| The `vectors` table and the `search` keyword table | Same columns and same keyword settings in both files (`Volocal/Memory/TimelineStore.swift:25-28, 33-34`). A test compares the columns of both. |
| Keyword branch and vector branch (`textCandidates`, `vectorCandidates`, `Volocal/Memory/TimelineSearch.swift:273-375`) | Shared, with three added parameters: which `kind` of row (today fixed to `'turn'`), "only these row ranges" (today the code can only exclude ranges, `:268`), and a limit on the keyword branch. The defaults leave memory search's SQL as it is, and its existing tests must pass untouched. |
| Query words (`SearchQuery`), rank fusion (`TimelineSearch.fuse`) | Shared as they are. |
| `packs` and `articles` tables; an index on `vectors(kind, seq)` | **New**, in the knowledge file only. |
| The article stage (below) and one vector per article | **New.** It calls the shared branches; memory search has no such stage. If memory search ever needs it, it can call the same code. |
| Turning ranked rows into results (title, passage, cut) | **New**; memory search's version returns conversation turns. |

Why a second file and not the timeline file: pack passages in the timeline's keyword table would change the word statistics memory search ranks with and slow it down, and the timeline file is part of the device backup (gigabytes of Wikipedia do not belong there). `knowledge.sqlite` gets its own `knowledge/` directory, excluded from backup; `TimelineStore` marks its directory as backed up today (`:114-122`), so that becomes an option, as does the vacuum setting of section 5. The store's `erase()` is never called on this file.

Why one knowledge file and not one per pack: one keyword index gives scores that compare across packs, which "merged into one ranked list" needs.

### The search model is always on the phone and always loaded

`knowledge_search` has no path for a missing or unloaded search model: the offline search embeds the query and goes on. Item K00 makes that true for the whole app.

It is not true on main today. The memory work built it otherwise, and its check asserts it:

| On main | Where |
|---|---|
| The file is fetched in the background after the three core models, one attempt per launch | `Volocal/Models/UnifiedModelManager.swift:94-99`, `Volocal/App/VolocalApp.swift:149` |
| The user can delete the file (Settings → Memory → Remove) | `Volocal/Settings/MemorySettingsView.swift:114-115`, `Volocal/Memory/EmbedderModel.swift:213` |
| It is loaded only in a break of the conversation, and only when there is room | `Volocal/Pipeline/IdleWork.swift:288-299`, `EmbedderModel.swift:162` |
| It is freed on a memory warning, in the background, before a chat model loads, and when memory is tight | `EmbedderModel.swift:85-90, 196-206`, `Volocal/LLM/LocalLlamaProvider.swift:332` |
| A search that finds it not loaded asks for a load and answers from keywords only | `Volocal/Memory/MemoryEmbedder.swift:155-163`, `Volocal/Pipeline/VoicePipeline.swift:196`, `Volocal/Memory/TimelineSearch.swift:164` |
| The memory check asserts each of these | `validation/t02.sh`: `:53-68` (the model removed, an offline start without it), `:70-79` (fetched in the background, loaded in a break), `:145-152` (memory warning), `:184` (chat model load), `:217` (background), from `:220` (Remove and Download in Settings) |
| The recall checks download and load the model when it is not there | `validation/t03.sh:68-73`, `validation/t03-remote.sh:56-61` |

What K00 changes:

- **Always on the phone.** The search model becomes the fourth required model (`Volocal/Models/ModelRegistry.swift:8-11`; `allModelsReady`, the first-launch screen and the download loop all go through that list). First launch downloads it with the other three, and the conversation screen does not open without it. Download and Remove are taken out of Settings → Memory.
- **Always loaded.** It is loaded while the loading screen is up, ahead of the chat model (`Volocal/App/VolocalApp.swift:140-141`, before `pipeline.configure`), by one call that takes the place of `loadIfPossible()` (`EmbedderModel.swift:145`). The break job (`Volocal/Pipeline/IdleWork.swift:288-299`) and the harness probe (`Volocal/Debug/HarnessCommandsSearch.swift:69`) no longer load it. It is never freed: the four frees and the room test go. The background download (`VolocalApp.swift:149`, `UnifiedModelManager.swift:94-99`) goes, because the file comes with the required models.
- **No "not loaded" path.** `embedQuery` (`Volocal/Memory/TimelineSearch.swift:76`, `Volocal/Memory/MemoryEmbedder.swift:155-163`) returns a vector or throws; it has no "not loaded" answer and no request for a load. `wordPieces` (`TimelineSearch.swift:77-78`), which answers nothing "when the model is not loaded", returns its value the same way. The listener for that request (`VoicePipeline.swift:196`) and `TimelineSearch`'s "embedder not loaded" result (`:164`) go, with the two unit tests of them (`VolocalTests/RecallTests.swift:475-482`, `VolocalTests/TimelineSearchTests.swift:206-208`). The test stand-ins follow the new signature (`TimelineSearchTests.swift:26`, `RecallTests.swift:37, 178`). When an embedding call itself fails, memory search does what it does today (keywords only). A row that has no vector yet is still found by its words, as today.
- **Memory.** A chat model is always fitted beside the search model (`Volocal/Models/ModelResolver.swift:55-99` then counts it as held). The app sets 60 MB aside for it (`EmbedderModel.swift:24`); 5.7 to 31.9 MB was measured.
- **The checks.** The steps of `validation/t02.sh` listed above assert the old behaviour. They are rewritten to assert the new one: the model is loaded after launch, after a memory warning, after the background and after a chat model load, and every search uses vectors. `validation/t03.sh` and `validation/t03-remote.sh` lose their download-and-load step. Of the harness actions (`Volocal/Debug/HarnessCommandsSearch.swift:156-165`), `download`, `remove`, `release` and `load` go; `state`, `start` and `memoryWarning` stay. `validation/x01.sh:53, 60` (the offline start) reads the required-models state, which then counts four models; its steps do not change.
- **The spec text.** Every place that describes a missing, removable or freed search model is corrected: `docs/ai/context-plan.md` section 4.9 and lines 581, 644, 655, 661, 675, 1488 and 1523-1524, and `docs/ai/initial-spec.md:225`.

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

- **The article stage gave the same results as the shared search without it**, at every number of candidate articles, and the right article was always among them. It is there for speed only; it does not change what is found.
- The two kinds of article vector tried (title plus intro embedded, or the average of the passage vectors) gave the same results. The average needs no extra embedding, so it is the choice.
- **On this sample the vector search alone did a little better than the hybrid** (34 against 31). The task asks for hybrid, and the keyword branch is also what finds candidate articles, so hybrid stays. 40 questions are too few to call the difference real; K02 measures it again on real packs and reports it.
- Keyword search over 2,017,340 passages on the Mac: 46 ms typical, 115 ms for the slowest 1 in 20, 160 ms worst.

The scripts, the 60 questions and the result tables of this sample are in `docs/ai/evidence/K02/sample/`.

**What this does not show.** 200 articles are not 10,000: finding the right article gets harder as packs are added. And every time above is a Mac time except the two phone figures quoted. K02 repeats the quality measurement on the real General pack plus one topic pack, and measures the times on the iPhone.

### Time per search on the iPhone

| Step | Time | Where the figure comes from |
|---|---|---|
| Query embedding | about 35 ms | measured on the iPhone by the memory work |
| Article scan (10,000 vectors) and passage scan (up to 5,000) | about 20 ms | worked out from 72 ms per 56,022 vectors, measured on the iPhone |
| Keyword search | not known | 46 to 160 ms on the Mac at 2 million passages |

The whole search is measured in K02 on the iPhone with the chat model loaded.

### How it is tested

- **Unit (Simulator):** a small fixture pack and a fake embedder: order of results, the article stage, fusion, the cut, passage number blocks after install and remove.
- **iPhone:** the fixture pack with the real model: known questions return the same top passage as the Mac run of the same questions (which shows the phone's query vectors agree with the pack's), and questions on uncovered subjects return an empty list.
- **Quality (Mac script, real packs):** the question set of section 7 gives the share of answers found in result 1 and in results 1 to 3, and the share of unanswerable questions that come back empty. These numbers are the record of how good the search is.

### The embedding model

| | |
|---|---|
| Model | `bge-small-en-v1.5`, 33.4 million parameters, 384 numbers per vector, MIT licence. The one memory search uses; nothing is recommended beside it. |
| File | 8-bit GGUF, 36.8 MB, already downloaded by the app for memory search; a required download with K00 |
| Memory on the iPhone | 5.7 to 31.9 MB measured by the memory work; the app sets 60 MB aside for it until it has measured a load (`EmbedderModel.swift:24`) |
| Speed on the iPhone | query embedding about 35 ms, on the CPU with 2 threads, measured inside a memory search |
| With Qwen loaded | The figures above are the memory work's. The same two numbers are measured again in K02 during a `knowledge_search` call with Qwen3.5-2B loaded. |

---

## 7. The minimum score

**What is scored.** Each result's closeness to the query, the number the shared fusion already carries for every row (`Fused.cosine`). A result is sent only if its own closeness is at or above the cut; results 2 and 3 are judged alone and never fill space.

**Why not memory recall's own rule.** Memory search has a rule for when a recalled row is good enough (`Volocal/Memory/RecallGate.swift`: the size of the largest drop in the corrected scores). It was tried on the same sample with the same formula. A cut that rejects every uncovered-subject question keeps 21 of 28 right answers with it, against 28 of 28 with plain closeness (`sample/gate_test.txt`). So the fitted number is a plain closeness, kept in a calibration file of the same form as memory recall's.

**What the sample shows.** Closeness of the top result for the 60 questions of section 6 (lowest / middle / highest):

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
- `scripts/knowledge/calibrate.py` runs the search of section 6 on the Mac with the same model file and writes `docs/ai/evidence/K02/calibration.json`: the cut, the model name and version, the pack format, and how many of each group are kept and rejected. The app reads the cut from that bundled file, as memory recall reads its own (`project.yml:43`).
- The rule always gives a cut. What it costs in right answers on the real packs is reported with it.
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

Each item: code, adversarial review, `scripts/review.sh pass`, then its tests and its iPhone check, once. K00, K01, K02 and K03 start together, each in its own lane. K03's first step is the two fixtures (the splitter's inputs and expected passages, and a fixture pack of a few articles); K01's splitter test and K02's tests use them. K02's calibration and its iPhone check wait for K03's General pack and for K00. K01's iPhone check waits for K00, because the web rule uses the search model. K04 follows K01, K02 and K03. K05 is last.

The harness command `knowledge_run` and the stand-in server `brave-stub.py` are test tools: the first runs the tool on the phone without a spoken turn, the second produces the answers Brave cannot be made to give on demand (a used-up quota, a server error, a slow reply).

### K00: the search model is always on the phone and always loaded

- **Files:** `Volocal/Models/ModelRegistry.swift`, `Volocal/Models/UnifiedModelManager.swift`, `Volocal/Models/OnboardingView.swift`, `Volocal/App/VolocalApp.swift` (M: the fourth required model, loaded before the conversation opens), `Volocal/Memory/EmbedderModel.swift` (M: the frees, the room test and `remove()` go), `Volocal/LLM/LocalLlamaProvider.swift` (M: line 332), `Volocal/Pipeline/IdleWork.swift` (M: loading is no longer work for a break), `Volocal/Models/ModelResolver.swift` (M: the search model counts as held), `Volocal/Memory/MemoryEmbedder.swift`, `Volocal/Memory/TimelineSearch.swift`, `Volocal/Memory/RecallBlock.swift`, `Volocal/Pipeline/VoicePipeline.swift` (M: the "not loaded" path goes), `Volocal/Settings/MemorySettingsView.swift` (M: Download and Remove go), `Volocal/Debug/HarnessCommandsSearch.swift` (M: `download`, `remove`, `release` and `load` go, and the probe's `load` argument), `validation/t02.sh`, `validation/t03.sh`, `validation/t03-remote.sh` (M: the steps in section 6), `VolocalTests/TimelineSearchTests.swift` (M: lines 26-27, 206-208 and 412-433), `VolocalTests/RecallTests.swift` (M: lines 37-42, 178-179 and 475-482), `VolocalTests/WordPieceTests.swift` (M: lines 20-24, the changed signature), `VolocalTests/UIRegistryCompletenessTests.swift` (M: lines 111-115), `VolocalTests/Resources/control-manifest.json` (M: regenerated), `docs/ai/context-plan.md`, `docs/ai/initial-spec.md` (M: the lines in section 6).
- **Tests (Simulator):** the search model is among the required models; nothing frees it (memory warning, background, chat model load); a chat model is fitted beside it.
- **iPhone check (`validation/t02.sh`, the rewritten steps):** after launch, after a memory warning, after the background and after a chat model load the model is loaded and a memory search uses vectors. `validation/t03.sh` and `t03-remote.sh` run again, because their first step changes.
- **Deps:** none.

### K01: the tool and the web source

- **Files:** `Volocal/Tools/KnowledgeTool.swift` (N), `Volocal/Knowledge/BraveSearch.swift` (N), `Volocal/Knowledge/PassageSplitter.swift` (N), `Volocal/App/NetworkGate.swift` (M: kind `search`), `Volocal/Memory/MemoryEmbedder.swift` and `Volocal/Memory/TimelineSearch.swift` (M: one call on the shared embedder that embeds a passage as stored text with a query's priority; the test fakes follow), `docs/ai/evidence/K01/calibration.json` (N: the web cut) and `project.yml` (M: bundle it), `Volocal/Debug/HarnessCommandsKnowledge.swift` (N: `knowledge_run {query}`; set the key; point the web address at the stand-in, debug builds only), `Volocal/Debug/HarnessCommands.swift` (M: wire), `scripts/knowledge/brave-compare.py`, `brave-questions.json`, `brave-stub.py` (N), `validation/k01.sh` (N), tests `VolocalTests/KnowledgeToolTests.swift`, `BraveSearchTests.swift`, `PassageSplitterTests.swift` (N).
- **The comparison is done** (section 3). This item commits its script as `scripts/knowledge/brave-compare.py` and writes the calibration file from its scores.
- **Tests (Simulator):** the rendered definition equals the literal; each of the five cases returns exactly its JSON, with the web and the packs faked; "web works, no match" never touches the packs; every unreachable cause reaches the packs; the line is never truncated; request shape, parsing and shaping (unusable snippets dropped, 20 to 55 words, sentences whole, at most 3); results come closest first and one under the cut is dropped, down to an empty `web` list; the splitter fixture.
- **iPhone check (`validation/k01.sh`):** `knowledge_run` against the stand-in: a match, no match, and each unreachable cause (with no pack installed these end in the error line); a reply slower than the timeout falls back within it; with the network cut, no attempt is made. With a real key: one live question returns `web` with the answer first, one question about a thing that does not exist returns an empty `web` list, and the time the embedding adds is reported.
- **Deps:** K03's splitter fixture. K00: the search model is loaded and the embedder's calls have their new form.

### K02: offline search

- **Files:** `Volocal/Knowledge/KnowledgeStore.swift` (N: schema, copying a pack file's rows in and deleting them, articles, results), `Volocal/Knowledge/KnowledgeSearch.swift` (N: article stage, fusion, cut), `Volocal/Memory/TimelineSearch.swift` (M: the three parameters), `Volocal/Memory/TimelineStore.swift` (M: the two open options), `scripts/knowledge/calibrate.py`, `questions.json` (N), `docs/ai/evidence/K02/calibration.json` (N, bundled), `project.yml` (M: bundle it), `validation/k02.sh` (N), tests `VolocalTests/KnowledgeSearchTests.swift`, `KnowledgeStoreTests.swift` (N).
- **Tests (Simulator):** both files have the same search-table columns; order of results, the article stage, fusion and the cut on the fixture pack with a fake embedder; nothing below the cut is returned; the existing memory search tests pass unchanged.
- **iPhone check (`validation/k02.sh`):** the fixture pack with the real search model, the fitted cut and the chat model loaded: answerable questions return the same top passage as on the Mac; uncovered questions return an empty list; time per search and the search model's memory.
- **Deps:** K00. K03: the fixture pack for the tests, the General pack for the calibration and so for the iPhone check.

### K03: pack builder, packs, hosting

- **Files:** `scripts/knowledge/build-pack.py`, `vital-lists.py`, `test-splitter.py` (N), fixtures `VolocalTests/Resources/passage-fixture.json`, `knowledge-fixture.vkp` (N). Outside the repo: the public repo `threadedstack/volocal-knowledge` with `packs.json`, the release assets and the licence text.
- **Check (Mac, in the builder):** every pack opens; its counts match its `meta`; its hash matches the catalog; a sample of its vectors matches a fresh embedding; its passages follow the splitter fixture.
- **On the iPhone:** this item has no app code. Its packs are proven on the phone by K04's check, which downloads and installs them.
- **Deps:** none.

### K04: download, install, remove, the Settings screen

- **Files:** `Volocal/Knowledge/KnowledgePacks.swift` (N: catalog, download, starting install and remove in the store, state for the screen), `Volocal/Models/ModelDownloader.swift`, `Volocal/Models/ModelFileStore.swift` (M: the pack file kind), `Volocal/Settings/KnowledgeSettingsView.swift` (N), `Volocal/Settings/SettingsTab.swift`, `Volocal/Settings/SettingsRootView.swift` (M: the tab), `Volocal/Models/OnboardingView.swift`, `Volocal/Models/UnifiedModelManager.swift`, `Volocal/App/SettingsStore.swift` (M: the first-launch offer), `validation/k04.sh` (N), tests `VolocalTests/KnowledgePacksTests.swift`, `KnowledgeSettingsTests.swift` (N), `VolocalTests/SettingsShellTests.swift` (M: the tab list at line 8), `VolocalTests/Resources/control-manifest.json` (M: regenerated).
- **Tests (Simulator):** installing the fixture pack makes its facts searchable and removing it takes them away (no text, keyword or vector row left, file smaller); a pack with another model name, model version, vector size or format is refused; an install cut off is cleaned up; sizes are shown before download; the filter narrows the list of packs; the tab, its controls, the key field and the credits exist.
- **iPhone check (`validation/k04.sh`):** download General from the real host, install it, ask a question it answers with `knowledge_run` (found), remove it, ask again (gone, space returned); the filter narrows the list on the screen; install and remove times.
- **Deps:** K01 (`knowledge_run`), K02, K03.

### K05: registration and the whole thing on the iPhone

- **Files:** `Volocal/Pipeline/VoicePipeline.swift` (M: register the tool), `validation/k05.sh` (N), `docs/ai/initial-spec.md`, `docs/ai/plan.md`, `docs/ai/gaps.md` (M: record the feature, as the project rules require for every decision).
- **iPhone check:** the same fact question online returns `web` (live Brave) and with the network cut returns `offline`, or an empty list when no installed pack covers it. The network is cut with the app's existing offline switch (`OfflineGuard`), which the project's offline proof uses. Airplane Mode itself is not part of the scripted check, because a script cannot switch it. Then one spoken fact question on the local path and one on the remote path: the model calls the tool, the result reaches it, the reply says what the result says.
- **Deps:** K01, K02, K04, and the decision on section 12, item 1.

### Definition of done, mapped

| # | Done when | Proven by |
|---|---|---|
| 1 | Each of the five cases returns exactly the JSON shown, with a test for each | K01 tests (all five); on the iPhone K01 (web cases, error) and K02 (offline cases) |
| 2 | Online returns `web`; offline returns `offline` or an empty list | K05 |
| 3 | Installing a pack makes its facts searchable; removing takes them away | K04 tests and iPhone check |
| 4 | Settings: install the packs, filter the list of packs | K04 |
| 5 | Existing tests pass; only approved files are touched | `scripts/test-changed.sh`, the list in section 10, and section 12, item 1 |

---

## 10. Proposed file list

**New**

- `Volocal/Tools/KnowledgeTool.swift`
- `Volocal/Knowledge/KnowledgeStore.swift`, `KnowledgeSearch.swift`, `KnowledgePacks.swift`, `PassageSplitter.swift`, `BraveSearch.swift`
- `Volocal/Settings/KnowledgeSettingsView.swift`
- `Volocal/Debug/HarnessCommandsKnowledge.swift`
- `VolocalTests/KnowledgeToolTests.swift`, `KnowledgeSearchTests.swift`, `KnowledgeStoreTests.swift`, `KnowledgePacksTests.swift`, `KnowledgeSettingsTests.swift`, `BraveSearchTests.swift`, `PassageSplitterTests.swift`
- `VolocalTests/Resources/knowledge-fixture.vkp`, `passage-fixture.json`
- `scripts/knowledge/build-pack.py`, `vital-lists.py`, `test-splitter.py`, `calibrate.py`, `questions.json`, `brave-compare.py`, `brave-questions.json`, `brave-stub.py`
- `validation/k01.sh`, `k02.sh`, `k04.sh`, `k05.sh`, and their pass records under `validation/passes/`
- `docs/ai/knowledge-search-plan.md`, `docs/ai/evidence/K01/`, `K02/`, `K04/`, `K05/`

**Changed**

| File | Change |
|---|---|
| `Volocal/Pipeline/VoicePipeline.swift` | register the tool; K00: the load-request listener goes |
| `Volocal/Memory/TimelineSearch.swift` | three parameters on the two search branches; defaults keep memory search as it is. K00: the "embedder not loaded" result goes. K01: the passage call on the embedder's protocol |
| `Volocal/Memory/TimelineStore.swift` | two options when a file is opened: excluded from backup, incremental vacuum |
| `Volocal/App/NetworkGate.swift` | network kind `search` and its message |
| `Volocal/Models/ModelDownloader.swift`, `ModelFileStore.swift` | the pack file kind |
| `Volocal/Settings/SettingsTab.swift`, `SettingsRootView.swift` | the Knowledge tab |
| `Volocal/Models/OnboardingView.swift`, `UnifiedModelManager.swift`, `Volocal/App/SettingsStore.swift` | the first-launch offer of General; K00: the search model among the required models |
| `Volocal/Models/ModelRegistry.swift`, `Volocal/Memory/EmbedderModel.swift`, `Volocal/Memory/MemoryEmbedder.swift`, `Volocal/Memory/RecallBlock.swift`, `Volocal/LLM/LocalLlamaProvider.swift`, `Volocal/Pipeline/IdleWork.swift`, `Volocal/Models/ModelResolver.swift`, `Volocal/App/VolocalApp.swift`, `Volocal/Settings/MemorySettingsView.swift`, `Volocal/Debug/HarnessCommandsSearch.swift` | K00: the search model is required, loaded before the conversation opens and never freed. `MemoryEmbedder.swift` also gets K01's passage call |
| `validation/t02.sh`, `validation/t03.sh`, `validation/t03-remote.sh`, `VolocalTests/TimelineSearchTests.swift`, `VolocalTests/RecallTests.swift`, `VolocalTests/WordPieceTests.swift`, `VolocalTests/UIRegistryCompletenessTests.swift`, `docs/ai/context-plan.md` | K00: the steps, cases and text that describe a missing or freed search model |
| `Volocal/Debug/HarnessCommands.swift` | wire the harness commands |
| `VolocalTests/SettingsShellTests.swift`, `VolocalTests/Resources/control-manifest.json` | the tab list and the regenerated control list |
| `project.yml`, `Volocal.xcodeproj/project.pbxproj` | bundle the two calibration files (web cut, pack cut); the project file is regenerated when files are added |
| `docs/ai/initial-spec.md`, `docs/ai/plan.md`, `docs/ai/gaps.md` | record the feature; K00: `initial-spec.md:225` |

**Outside the repo:** the public repo `threadedstack/volocal-knowledge`.

**Not on the list, waiting for a yes or no** (section 12, item 1): `validation/c03-budget.sh` and its baseline `validation/c03-prompt-baseline.json`.

---

## 11. Looked at and not chosen

| Option | Why not |
|---|---|
| A SQLite vector extension (the seven looked at are listed under this table) | Each would be a second vector store beside memory search's. On their own merits none is ahead either: see the list. |
| A different embedding model (e5-small-v2 and nomic-embed score about 9 points higher on question answering) | A second model in memory beside the chat model, and a second process. |
| Smaller vectors (8-bit, 16-bit, or 1-bit with a second pass) | Would cut a 10,000-article library from about 4.7 GB to about 1.5 to 2.7 GB. It changes the storage memory search shares, and the quality loss for this model is not measured. A separate decision for both features. |
| Storing vectors 1,024 to a row | 26% smaller and about 3 times faster to scan, but it changes how memory search writes and deletes single rows. Also a decision for both features. |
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

## 12. Outside the scope: found, reported, not fixed

1. **One check relies on a turn with no tool on offer.** Today the only tool is `look`. It is offered when all of these hold (`Volocal/Vision/VisionCoordinator.swift:85-89`): the camera mode is "on request", which is the default (`Volocal/App/SettingsStore.swift:118`); nothing blocks vision (`currentGate.blocker`); and the app is set to remote only, or the local model has its vision file (that dependence on the LLM mode is item 4 below). Otherwise (camera off or continuous, vision blocked, a local model without a vision file) no tool is offered and the prompt has no tool block. `knowledge_search` is offered always, so those prompts gain a tool block, and the mood instruction takes its "call it first" opening with it (`Volocal/Persona/PromptComposer.swift:22-31`). Found by reading, not by running:
   - `validation/c03-budget.sh:120-142` switches the camera off to get a turn without a tool and asserts `"<tools>" not in prompt`; `:57-68` and `:160-168` hash that prompt and compare it with `validation/c03-prompt-baseline.json`. With `knowledge_search` registered the phone has no such turn. This check needs new expected values. That is a change to another item's check, so K05 (registration) waits for a yes on it.
   - `validation/v04.sh:164-178` runs a whole spoken turn, which will have two tools on offer where it has one. What it expects does not change; whether it still passes is known when it runs.
   - Not affected: the unit tests (in the test host the tool is off unless a test turns it on, section 2), and the checks that name their tools to the harness commands `tool_pass` and `tool_decide` (`Volocal/Debug/HarnessCommandsTools.swift:69-72`).

   K00 to K04 do not touch any prompt and are not held up.
2. **`look` ends the turn** (`Volocal/Tools/LookTool.swift`, `final = true`; `Volocal/Tools/ToolLoop.swift`, `Rounds.record`). The trained pattern "look, then knowledge_search" cannot happen while that holds.
3. **Two things were set with `look` as the only tool.** With `look` among the tools the mood instruction opens "If the user wants you to look at something, read text aloud, describe or identify something, call the look tool first, with no mood tag. Otherwise begin every reply with" (`Volocal/Persona/PromptComposer.swift:28-30`), which names no other tool. And the call-or-reply threshold (`Volocal/Tools/NativeToolCalling.swift:33`, `calibratedThreshold = 0.35`) was fitted with only `look` on offer. The wording and the number are not changed by this plan. Whether fact questions reach `knowledge_search` with both tools on offer shows in K05; if they do not, that is a report, not a fix.
4. **`look` depends on the LLM mode.** In remote-only mode `look` is offered with no local vision file, because the pictures go to the server (`Volocal/Vision/VisionCoordinator.swift:33-35, 88`, and `:140`, which loads no local vision file in that mode). In local mode it needs the local model's vision file: with a text-only local model, or while that file is missing, downloading or failed, `look` is not offered (`:40-50`). The vision file does download with a model by default (`Volocal/Models/ModelDownloader.swift:131, 154`). This is the camera work's code, not this plan's; reported because every feature has to exist in local mode.
