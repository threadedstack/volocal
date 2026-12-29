# knowledge_search: spec and plan

Status: **approved 2026-12-25; building since 2026-12-27** on main `bf2eeb9c`, which had Volocal v3 (`threadedstack/volocal`, `volocal-v3-Q4_K_S.gguf`, trained on the `knowledge_search` definition below) as the default model on the phone and on the Mac server. Items K00 to K05 build in lanes `k00` to `k05`. Line references are as of that main.

Words used below:

- **Passage**: 20 to 55 words of an article, whole sentences.
- **Vector**: the 384 numbers the search model turns a text into.
- **Closeness**: the cosine of two vectors, from 0 (unrelated) to 1 (same meaning). It is the number memory search ranks by.
- **Rank fusion**: how memory search merges its keyword list and its vector list into one. Each list gives a row 1 / (60 + its place); the sums decide the order.

---

## 1. What is built

| Part | What is built |
|---|---|
| Tool | `knowledge_search`, with the definition from the task document, always offered, registered after the memory tool. |
| Web search | Brave's **LLM Context** endpoint with a **user-supplied key**, typed in Settings and kept in the Keychain. |
| Weak web matches | A web result is sent only if its closeness to the query is at least **0.76**, measured with the shared search model. |
| Web timeout | **2 seconds** for the request, then offline search. A phone that knows it is offline skips the web with no wait. |
| Embedding model | The model memory search loads (`bge-small-en-v1.5`, the same file, settings and query prefix). It is always on the phone and always loaded (item K00). |
| Embedding search in SQLite | The memory search's own: vectors as float32 blobs in an ordinary table, scanned with Apple's Accelerate maths library. |
| Where passages live | A second database file, `knowledge.sqlite`, opened by the same store class, with the same two search tables. |
| Hybrid search | The memory search's keyword branch, vector branch and rank fusion, with an article stage in front: candidate articles are picked first and only their passages are scanned. |
| Packs | A **General** pack (999 articles) offered at first launch, plus **11 topic packs**. Full article text from Wikipedia's Vital Articles lists. |
| Hosting | Release assets of a public GitHub repo, with a small catalog file the app reads. |
| Settings | A **Knowledge** tab: web key, the list of packs with a filter, credits. |
| `look`, then `knowledge_search` | `look` is not `final`, so after a picture the model can call `knowledge_search` about what it saw (item K05). |
| When the model calls it | A call threshold for the offer that holds `knowledge_search`, measured on Volocal v3 with the memory tool's method (item K05). |

---

## 2. The tool

`Volocal/Tools/KnowledgeTool.swift`, a `Tool` like `MemoryTool`.

- `name = "knowledge_search"`, the description from the task document, one required string field `query` with no help text. `ToolJSON.openAIFunction` (`Volocal/Tools/Formats/ToolJSON.swift:349-358`) then renders the definition exactly as given. A test compares the rendered string with the literal, byte for byte.
- Always offered, also offline (`enabled` true, `needsNetwork` false), as `search_memory` is (`Volocal/Tools/MemoryTool.swift:37`).
- Not `final`: the model speaks after reading the result.
- `maxResultChars = Int.max`, so the loop never appends "... (truncated)" to the JSON. The tool bounds its own output: at most 3 results of one passage each.
- Registered in `VoicePipeline` after `memoryTool` (`Volocal/Pipeline/VoicePipeline.swift:151`). It runs through the existing tool loop. Registration is the last step (item K05), because it changes what existing checks expect (section 10).
- Several calls in one turn (the training contract: "trained up to 4", "one result per call, in the same order") run through the existing tool loop, which runs every call of a step and returns the results in call order (`Volocal/Tools/ToolLoop.swift:5-6, 40-41`). A K01 test runs two `knowledge_search` calls in one step and gets two results in that order.

### `look`, then `knowledge_search`

The training contract: "After a result, the model may call another tool before it speaks. Allow at least 3 rounds per user message. `look` followed by `knowledge_search` is a trained pattern." Its check 4: "Show an object and ask a fact about it. Expect `look`, then `knowledge_search`, then one spoken reply."

K05 makes `look` not `final` (`Volocal/Tools/LookTool.swift:13, 18, 21`). A `look` result then does not end the tool rounds (`Volocal/Tools/ToolLoop.swift:25`): the pass after a picture offers the tools again, and the model either speaks or calls `knowledge_search` about what it saw.

On the pass after a picture, with the tools on offer:

1. **How the reply starts.** The prompt does not end in the opening of the mood tag, `[mood:`. The model's first token decides between a call and the mood tag (`Volocal/LLM/LocalLlamaProvider.swift:1077-1080`), as on every pass that offers tools.
2. **The call decision.** The decision against the threshold and the call grammar run on that pass (`:1152`, `:1165-1167`).
3. **The request to a remote model.** The request of that pass carries the tools and nothing that forbids a call (`Volocal/LLM/RemoteOpenAIProvider.swift:155-160`).

A question the picture alone answers still ends in one spoken reply; the checks that run `look` turns run again as they are (section 10).

### When the model calls it

The app decides "call or speak" from the model's own probability of the call opener, against a threshold that belongs to the set of tools on offer (`Volocal/Tools/NativeToolCalling.swift:50-53`). Registering `knowledge_search` makes the normal offer `search_memory` + `knowledge_search`. K05 measures that offer's threshold the way the memory work measured its own (`docs/ai/evidence/T04/call-calibration.json`, `VolocalTests/MemoryCallThresholdTests.swift`):

- **Phrases:** `VolocalTests/Resources/knowledge-phrases.json`, in the memory set's three groups and sizes (core 12, calibration 42, held-out 36). Each row expects `knowledge` (a fact question), `memory` (a memory question, taken from `memory-phrases.json`) or `none` (a sum, chat, feelings or an opinion). These are the behaviours the model is trained on (the training contract: a fact question, "even an easy one", and "Is it true that...?" call `knowledge_search`; "a sum, chat, feelings or an opinion" gets a reply with no call), and the `knowledge` rows hold both kinds of fact question. Fact questions that `memory-phrases.json` lists as unrelated expect `knowledge` here.
- **Measurement:** with Volocal v3 loaded, the harness command `tool_decide` on the phone gives the opener's probability for each phrase with both tools on offer, and again with all three (`look`, `search_memory`, `knowledge_search`) on offer. The table is committed as `docs/ai/evidence/T04/call-calibration.json` (the existing table, new sets added) with the model's name.
- **Rule:** the memory work's. On core and calibration, the value with the largest gap between the share of `knowledge` and `memory` phrases that call and the share of `none` phrases that call; ties go to the higher value. The held-out phrases are never used to choose.
- **Code (as built):** the table forced a change. On core and calibration the rule's value is 0.99, and 0.40 lets more unrelated phrases call (4 of 23 against 2 of 23). `NativeToolCalling.knowledgeOfferThreshold = 0.99` is returned by `threshold(for:)` for the exact offer `["search_memory", "knowledge_search"]`; every other offer keeps what it had (0.40). All 51 `knowledge` and `memory` phrases call at 0.99 (lowest 0.9956); of the 39 unrelated phrases 3 call at 0.99 against 8 at 0.40. `KnowledgeCallThresholdTests` recomputes the value from the committed table. The change was reported to the user and posted on issue #1.

The offers that hold `look` keep 0.40 on one condition that K05 checked on the same phrases with all three tools on offer: at 0.40, the share of `knowledge` and `memory` phrases that call is at least the share on the two-tool offer at its value. It holds (51 of 51 on both), so the three-tool offer keeps 0.40, as `KnowledgeCallThresholdTests` asserts. The threshold decides only whether a call is made; which tool is named is the model's own output.

### What it returns

One line of JSON written with `ToolJSON.dumps` (the `", "` and `": "` spacing of the examples), through the existing tool-result path. The error line goes out as result kind `error`.

| Case | Return |
|---|---|
| Web has a useful match | `{"source": "web", "results": [{"title": "...", "text": "..."}]}` |
| Web works, no useful match | `{"source": "web", "results": []}` |
| Web unreachable, packs have a match | `{"source": "offline", "results": [{"title": "...", "text": "..."}]}` |
| Web unreachable, packs have no match | `{"source": "offline", "results": []}` |
| No web answer, and no pack installed or the pack search throws an error | `{"error": "no connection, no offline knowledge installed"}` |

- 1 to 3 results, best first. Only `title` and `text`.
- `text` is one passage of about 20 to 55 words, copied as it is (a web passage as it is after step 1 of the shaping in section 3). Nothing is cut out of a sentence or reworded.
- A year the source gives in the same passage as the fact ("As of 2025, ...") stays in the text. A K01 test sends a result whose text starts "As of 2025, ..." through the tool and finds it unchanged in the JSON.
- A result that does not pass the minimum score is never sent (web: section 3; packs: section 6). Fewer than 3, or none, is a normal outcome.
- No pack names, scores or download hints.

### Order

1. If the phone knows it is offline (`NetworkGate.shared.isOffline`) or no key is set, skip the web. With no key the answer comes from the packs and says `offline`, also when the phone is online.
2. Otherwise ask Brave. HTTP 200 with a readable body is "web works": return `web`, with results or an empty list. This does not fall through to the packs.
3. Anything else is "web unreachable": timeout, no route, any status other than 200 (bad key, used-up quota, plan errors, server errors), an unreadable body, or a response whose passages cannot be scored because an embedding call throws. Search the packs.
4. No pack installed, or the pack store throws a database error: the error line.

---

## 3. Web search: Brave

`Volocal/Knowledge/BraveSearch.swift`: one request, one parser, one shaping function.

**The key.** The user pastes their own Brave key in Settings → Knowledge. It is kept in the Keychain and sent only to Brave. Without a key the tool goes straight to the packs.

**The request.** Brave's LLM Context endpoint: `GET https://api.search.brave.com/res/v1/llm/context` with `q`, `context_threshold_mode=strict` and `maximum_number_of_urls=3`, and the key in the `X-Subscription-Token` header. The response lists pages (`grounding.generic[]`), each with `url`, `title` and `snippets[]`.

**The web cut: 0.76.** A web result is sent only if its closeness to the query is at least 0.76. The rule: on the 30 real questions of set 1, every question with no answer returns an empty list and the cut drops no answer. There the closest result of a question with no answer scores 0.744, and the lowest result an answer depends on scores 0.766. On the 30 questions of set 2, which had no part in choosing it, the cut empties 9 of the 10 questions with no answer and drops 1 of the 20 answers. The questions, the closeness of every result and the scripts are in `docs/ai/evidence/K01/brave-compare/`; `table.py` prints these counts from them. K01 writes `docs/ai/evidence/K01/calibration.json` with three fields: the cut, the search model's name and its version. The app reads the cut from that bundled file, as the pack cut is read (section 6).

**Shaping a response into results.** For each returned page, in Brave's order, up to 3:

1. Drop snippets that are JSON or table data. Take the HTML tags and the markdown marks out of the rest (headings, bold and italic marks, list marks; a link keeps its words and loses its address), so `text` is plain.
2. Split the rest into passages with the splitter the packs use (section 4). A passage under 20 or over 55 words is dropped.
3. Take the passage that holds the most of the query's words (the word rule memory search uses, `SearchQuery.terms`). A page whose best passage holds none is dropped.
4. Embed the passages taken (3 at most) with the shared search model, as stored text, and the query as memory search embeds a query. A result whose closeness to the query is under the web cut is dropped. The rest are sent closest first.
5. `title` is the page title Brave returns.

If nothing is left: `{"source": "web", "results": []}`.

**Timeout: 2 seconds** for the request to Brave, one constant. The embedding of step 4 runs after the response has arrived and is not inside the 2 seconds.

**Network gate.** `NetworkGate` (`Volocal/App/NetworkGate.swift:6-11`) gets a third kind of traffic, `search`, beside `download` and `remote`, with its message in `NetworkGateError` (`:19-25`). The request passes through the gate (`:33-36`). The tool checks `isOffline` first and makes no attempt offline.

**The key in checks.** The live steps of `k01.sh` and `k05.sh` read the key from `~/.config/tdsk` (the entry whose name contains `BRAVE` in a file's `env:` block) and never write it to a file in the repo.

---

## 4. Knowledge packs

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
- The sizes are estimates from two samples of 200 random articles each, one of level 3 and one of level 4. The builder writes each pack's true sizes into the catalog; those are the ones the app shows.
- Level 3's articles are also in level 4. The builder leaves them out of the topic packs so nothing is stored twice; the topic rows above show whole sections, so the real topic packs are about 1,000 articles smaller in total.
- **General is offered at first launch.** The first-launch screen gets one row, "Offline knowledge: General", with both sizes and a switch that starts on. It downloads in the background once the required models are on the phone, under the rules model downloads already follow, and never holds up the first conversation. Anyone who skips it, or already has the app, finds it first in Settings → Knowledge.

### Size of 10,000 full articles

Measured on the sample of 200 random level 4 articles: 6,110 words and 194 passages per article on average, 31.5 words per passage. So 10,000 articles are about 1.94 million passages.

| Part | Download | On the phone |
|---|---|---|
| Text | 387 MB | 387 MB |
| Keyword index | not downloaded; built at install | 225 MB (116 bytes per passage, measured) |
| Embeddings (384 float32 numbers = 1,536 bytes per passage) | 2.98 GB | 4.03 GB (2,077 bytes per row in the memory search's table, measured) |
| Article vectors, article rows and the lookup index on the vector rows | about 20 MB | about 50 MB (estimated) |
| **Total** | **about 3.4 GB** | **about 4.7 GB** |

### Passages

- Whole sentences are added until the passage has at least 20 words; a sentence that would take it past 55 starts the next one.
- A single sentence longer than 55 words becomes a passage of its own.
- A passage left under 20 words (the next sentence would take it past 55, or the text ends) is joined to the passage before it when the two together stay at or under 55 words. Otherwise it stays as it is.
- A passage under 20 or over 55 words stays in the pack, so the article text is complete, but is never returned as a result.
- The same rule runs in the pack builder (Python) and on the phone (Swift, for web text). One fixture file of inputs and expected passages is checked by both.
- The article title is stored with every passage through its article row (title, source link, licence, revision id), and is what `title` returns.

### Pack file

One SQLite file per pack (`<id>.vkp`), not compressed.

| Table | Holds |
|---|---|
| `meta` | pack format version (1), pack id and title, model name (`bge-small-en-v1.5-q8_0`), model version (the hash of the model file), vector size (384), data date, article and passage counts |
| `articles` | title, source URL, licence, revision id, first and last passage number, the article's own vector (section 5) |
| `passages` | passage number, text, vector |

**Refused:** a pack whose format version, model name, model version or vector size differ from the app's own search model (`Volocal/Memory/EmbedderModel.swift:12-24`). The same four values are in the catalog, so a pack that would be refused is shown as not usable and cannot be downloaded.

### Catalog and hosting

- A public repo, `threadedstack/volocal-knowledge`. Pack files are release assets, which download without sign-in. The repo's README carries the licence and credit below.
- `packs.json` in the repo lists each pack: id, title, article count, download size, installed size, checksum (sha256), the four values above, data date, URL. The app reads it when the Knowledge tab opens.
- Downloads go through the existing `ModelDownloader` (resume, checksum, free-space check, network gate). It gets a second kind of file beside the `.gguf` model file (`Volocal/Models/ModelFileStore.swift:19-25`, `Volocal/Models/ModelDownloader.swift:456-460`): a pack, with the SQLite header in place of the model header, its own directory, never listed under Brain.
- Creating that repo and publishing Wikipedia-derived packs is a public act. It happens in item K03, after approval.

### Install and remove

- **Size before download**: each row shows download and installed size. The free-space check before download covers both (the pack file and its copy exist together during install).
- **Install** gives the pack a block of passage numbers and a block of article numbers after the last ones in use, records both in `packs` (with the pack's title, counts, sizes and data date), and copies the rows into `knowledge.sqlite` in batches: text and keyword entries into `search`, passage and article vectors into `vectors`, articles into `articles`. A passage's number is its row id in the keyword table, so the store reads the text of 3 results and deletes a pack's keyword entries by row id, with no scan. Then it deletes the pack file. Progress is shown. A pack is searched only once its `packs` row says `ready`; an install cut off by a kill is cleaned up at the next launch.
- **Remove** deletes the pack's text, keyword entries and passage vectors by its block of passage numbers, its article rows and article vectors by its block of article numbers, then its `packs` row. The freed space goes back to the phone (SQLite's incremental vacuum, a setting made when the file is created that lets freed pages be released without rewriting the file). From the first moment of removal the pack is no longer searched.

### Credit and licence

Wikipedia text is CC BY-SA 4.0: give credit, link the licence, say the text was changed, and share under the same licence.

- Each article row keeps its source URL, licence and revision id.
- Settings → Knowledge → Credits: text from Wikipedia, the licence name with its link, "split into passages", the data date, and per pack a link to its article list in the packs repo.
- The packs repo states the same licence.

### Pack builder (Mac)

`scripts/knowledge/build-pack.py`: reads a Vital Articles list, fetches each article's plain text and revision id from Wikipedia's API one request at a time (with a User-Agent that names the project, and waiting as long as Wikipedia asks when it answers "too many requests"), drops headings and the reference sections, splits the text, embeds the passages with `llama-embedding` and the settings `scripts/fixtures/recall-calibrate.py` uses for the memory calibration (same model file, on the CPU), and writes the pack file and its catalog entry. Passages get no prefix; only queries do, as in memory search.

---

## 5. Offline search

### What is shared with memory search, and what is new

| Part | Status |
|---|---|
| The search model, its settings, the query prefix (`MemoryEmbedder`, `EmbedderModel`) | Shared as they are. Item K00 changes when the model is loaded (below). |
| The store class (`TimelineStore`): opening, statements, transactions | Shared. Opened on a second file with a knowledge schema. |
| The `vectors` table and the `search` keyword table | Same columns and same keyword settings in both files (`Volocal/Memory/TimelineStore.swift:25-28, 33-34`). A test compares the columns of both. |
| Keyword branch and vector branch (`textCandidates`, `vectorCandidates`, `Volocal/Memory/TimelineSearch.swift:276-376`) | Shared, with added parameters. Both branches: which `kind` of row (`'turn'` for memory search, `:311`, `:329`). The keyword branch: a limit. The vector branch: "only these row ranges" on its `seq` column, served by the new index on `vectors(kind, seq)`. The keyword list's top 200 are narrowed to the candidate articles in Swift, by passage number. The defaults leave memory search's SQL as it is, and its existing tests must pass untouched. |
| Query words (`SearchQuery`), rank fusion (`TimelineSearch.fuse`) | Shared as they are. |
| `packs` and `articles` tables; an index on `vectors(kind, seq)` | **New**, in the knowledge file only. |
| The article stage (below) and one vector per article | **New.** It calls the shared branches. |
| Turning ranked rows into results (title, passage, cut) | **New.** |

`knowledge.sqlite` is one file for all packs, in its own `knowledge/` directory, excluded from backup. `TimelineStore` gets two options for when a file is opened: excluded from backup (it marks its directory as backed up otherwise, `:114-122`) and the vacuum setting of section 4.

### The search model is always on the phone and always loaded (item K00)

The offline search embeds the query and goes on: the search model is always there. K00 builds that for the whole app.

- **Always on the phone.** The search model becomes the fourth required model (`Volocal/Models/ModelRegistry.swift:8-11`; `allModelsReady`, the first-launch screen and the download loop all go through that list). First launch downloads it with the other three, and the conversation screen does not open without it. The background download goes (`Volocal/App/VolocalApp.swift:149`, `Volocal/Models/UnifiedModelManager.swift:94-99`). The Search section of Settings → Memory goes (`Volocal/Settings/MemorySettingsView.swift:108-127`: the row with the model's state, Download, Remove and the footer), with its texts (`:12`, `:14-20`), `remove()` (`Volocal/Memory/EmbedderModel.swift:214`) and the test that reads the texts (`VolocalTests/TimelineSearchTests.swift:413-425`).
- **Always loaded.** It is loaded while the loading screen is up, ahead of the chat model (`VolocalApp.swift:140-141`, before `pipeline.configure`), by one call that takes the place of `loadIfPossible()` (`EmbedderModel.swift:145`). The break job (`Volocal/Pipeline/IdleWork.swift:288-299`) and the harness command `embed_probe` (`Volocal/Debug/HarnessCommandsSearch.swift:96-100`) no longer load it, and `embed_dump` loses its "not loaded" error (`:277-279`). It is never freed: the four frees and the room test go (`EmbedderModel.swift:85-90, 196-206`, `Volocal/LLM/LocalLlamaProvider.swift:332`), and with them the break job's two "freed under us" exits (`IdleWork.swift:318, 324`) and the test of the room test (`VolocalTests/TimelineSearchTests.swift:427-433`).
- **No "not loaded" path.** `embedQuery` (`Volocal/Memory/TimelineSearch.swift:78`, `Volocal/Memory/MemoryEmbedder.swift:155-165`) returns a vector or throws. The request for a load and its notification go (`MemoryEmbedder.swift:70-71, 248-250`) with their listener (`Volocal/Pipeline/VoicePipeline.swift:197-199`). `wordPieces` (`TimelineSearch.swift:79-80`, `MemoryEmbedder.swift:212-220`) returns its value. The loaded flag goes (`MemoryEmbedder.swift:67-68, 132, 139, 156`), and its readers follow: `remember(_:)` (`TimelineSearch.swift:213-215`), the break job (`IdleWork.swift:318, 324`) and `embed_dump`. So do the protocol's comment (`TimelineSearch.swift:75`) and the two places that take a missing vector for "not loaded" (`:118-121`, `:188-191`). `TimelineSearch`'s "embedder not loaded" result goes (`:167`, named in the comments at `:145` and `Volocal/Memory/RecallBlock.swift:105`), with the two unit tests of the not-loaded case (`VolocalTests/RecallTests.swift:519-526`, `VolocalTests/TimelineSearchTests.swift:204-208`, its first half). The test stand-ins follow the new signature (`TimelineSearchTests.swift:23-28`, `RecallTests.swift:31-42, 175-179`, `VolocalTests/MemoryToolTests.swift:227-231`, `VolocalTests/WordPieceTests.swift:20-24`). The comments that describe an absent model are corrected (`Volocal/Tools/MemoryTool.swift:15`, `Volocal/Pipeline/VoicePipeline+MemoryTool.swift:32-33`, `VoicePipeline.swift:956`). When an embedding call throws, memory search answers from keywords alone, recall is skipped for that turn, and the memory tool answers from the plain search (`VoicePipeline+MemoryTool.swift:36-43`). A row with no vector yet is found by its words. A `TimelineSearch` built with no embedder (`TimelineSearch.swift:92`), which unit tests of the keyword branch use, is not changed.
- **Memory.** A chat model is always fitted beside the loaded search model: the footprint the fit starts from already holds it, and `ModelResolver` stops subtracting it (`Volocal/Models/ModelResolver.swift:56`). The `searchFits` log (`:99-100`) goes with the room test.
- **The checks.** `validation/t02.sh` is rewritten at `:54-70`, `:71-85`, `:145-153`, `:179` and `:210` to assert that the model is loaded after launch, after a memory warning, after the background and after a chat model load, and that every search uses vectors. Its step that drives Remove and Download in Settings (`:219-234`) goes with those controls. `validation/t03.sh:68-73` and `validation/t03-remote.sh:56-61` lose their download-and-load step. Of the harness actions (`HarnessCommandsSearch.swift:184-193`), `download`, `remove`, `release` and `load` go; `state`, `start` and `memoryWarning` stay. `validation/x01.sh` and `validation/f08.sh` run again as they are: the required-models state counts four models and the first-launch screen has one more row. The regenerated control list has one more retry control, and `VolocalTests/UIRegistryCompletenessTests.swift` loses the search-row cases (`:111-115`). `VolocalTests/WordPieceTests.swift:10-14` no longer loads and frees the model.
- **The spec text.** Every place that describes a missing, removable or freed search model is corrected: `docs/ai/context-plan.md` section 4.9 (`:644-664`) and lines 526, 549, 580, 673-674, 846, 1100, 1489-1490 and 1525-1526, and `docs/ai/initial-spec.md:224, 225, 227`.

### How a search runs

1. **Keyword list.** The shared keyword branch over all installed passages, best first, top 200.
2. **Candidate articles.** Two orders of articles are merged with the shared rank fusion: the order in which articles first appear in the keyword list, and the order by closeness of the query vector to **one vector per article**. The top 10 articles go on. The article vector is the normalised average of the article's passage vectors, made by the pack builder and stored in the same `vectors` table (`kind = 'article'`). Finding the closest articles is the shared scan, over about 10,000 rows when every pack is installed.
3. **Vector list.** The shared scan over the passages of those 10 articles only (about 2,000 to 5,000 rows).
4. **One ranked list, then the results.** The shared `fuse(keyword list, vector list)`, both limited to those articles, is the list of candidate passages. Of its rows, the 3 with the highest closeness to the query that are at or above the minimum score (section 6) and are 20 to 55 words are returned, closest first (a tie keeps its place in the fused list). The keyword branch decides which articles and passages are candidates; it does not decide which are returned.

Steps 1 and 2 are how the best articles for a query are found; steps 3 and 4 find the passage inside them. The embedding search reaches every installed pack through the article vectors, and the keyword search through the one index.

### The embedding model

| | |
|---|---|
| Model | `bge-small-en-v1.5`, 33.4 million parameters, 384 numbers per vector. The one memory search uses. |
| File | 8-bit GGUF, 36.8 MB; a required download with K00 |
| Memory on the iPhone | How much the app's memory grows when the model loads: 22.6 MB, loaded before the chat model and with Volocal v3 loaded after it (`docs/ai/evidence/T02/memory-speed.json`) |
| Speed on the iPhone, with Volocal v3 loaded | query embedding 33 to 37 ms, on the CPU with 2 threads (`docs/ai/evidence/T02/memory-speed.json`) |

---

## 6. The minimum score

**What is scored.** Each result's closeness to the query, the number the shared fusion carries for every row the vector branch scanned (`Fused.cosine`). Here that is every row of the list: it holds only passages of the candidate articles, and all of those are scanned. A result is sent only if its own closeness is at or above the cut; results 2 and 3 are judged alone and never fill space.

**The rule.** The cut is the lowest value at which no question about an uncovered subject gets a result. A question about a subject no installed pack holds returns `results: []`. A question about a subject the packs hold, asking a fact the article does not have, returns the closest passage of that subject.

**How the cut is fitted (item K02).**

- On the real General pack plus one topic pack.
- Question set `scripts/knowledge/questions.json`: 120 answerable (answer text and article recorded; half in article intros and half in bodies; half worded as a person asks and half as the short queries a small model writes), 40 on subjects in no pack, 40 on covered subjects with a missing fact. Each is checked by program against the pack text.
- The cut is fitted from the app's own search on the iPhone. General and one topic pack are installed from pack files copied to the phone (`scripts/device.sh push`, as `validation/v06.sh:29` copies its pictures) by the store's own install. A harness command of debug builds (`knowledge_calibrate`) runs each question through the search of section 5 with the cut off and returns the top results with their closeness and passage numbers.
- `scripts/knowledge/calibrate.py` sends the questions, fits the cut by the rule above and writes `docs/ai/evidence/K02/calibration.json`: the cut, the model name and version, the pack format, the rows per question, and how many of each group are kept and rejected. A unit test recomputes the cut from the committed rows. The app reads the cut from that bundled file, as memory recall reads its own (`project.yml:43`).
- The cut belongs to one model and one pack format. A pack built with another is refused (section 4).

---

## 7. Settings → Knowledge

A new tab `knowledge` after `memory` (`Volocal/Settings/SettingsTab.swift:6`).

1. **Web search.** Brave key field (saved to the Keychain, shown masked, with Remove).
2. **Packs.** General first, then the topics. Each row: title, article count, download and installed size, data date, and Download / progress with Cancel / Remove. A pack that does not match the app's search model is shown as not usable. Without a connection the catalog cannot be read: the list then shows the installed packs from the phone's own `packs` rows, each with Remove.
3. **Filter.** A text field above the list of packs. Typing narrows the list to the packs whose title contains the text; clearing it shows them all.
4. **Credits.** As in section 4.

Every control carries `.harnessControl(id:)`, as the project requires; the control list is regenerated.

---

## 8. Work items

Each item: code, adversarial review, `scripts/review.sh pass`, then its tests and its iPhone check, once. K00, K01, K02 and K03 start together, each in its own lane.

- K03's first step is the fixtures (the splitter's inputs and expected passages, and two fixture packs of a few articles each); K01's splitter test and K02's tests use them.
- K01 and K02 build on the embedder's calls as K00 leaves them. Each starts with its parts that do not touch the embedder (K01: the splitter, the Brave client, the tool's results, the stand-in server; K02: the store and its schema) and takes K00's merge before the parts that do.
- K00, K01 and K02 all change `Volocal/Memory/TimelineSearch.swift`, in different declarations (K00 and K01 the embedder's protocol and its uses, K02 the two search branches). K00 merges first; each later lane takes main first, as every lane does.
- K02's harness commands, its calibration and its iPhone check wait for K01's merge (the harness file and the tool) and for K03's General pack. K04 follows K00, K01, K02 and K03. K05 is last.

The harness command `knowledge_run` and the stand-in server `brave-stub.py` are test tools: the first runs the tool on the phone without a spoken turn, the second produces the answers Brave cannot be made to give on demand (a used-up quota, a server error, a slow reply).

### K00: the search model is always on the phone and always loaded

- **Files:** `Volocal/Models/ModelRegistry.swift`, `Volocal/Models/UnifiedModelManager.swift`, `Volocal/Models/OnboardingView.swift`, `Volocal/App/VolocalApp.swift` (M: the fourth required model, loaded before the conversation opens), `Volocal/Memory/EmbedderModel.swift` (M: the frees, the room test and `remove()` go), `Volocal/LLM/LocalLlamaProvider.swift` (M: line 332), `Volocal/Pipeline/IdleWork.swift` (M: loading is no longer work for a break), `Volocal/Models/ModelResolver.swift` (M: the search model counts as held), `Volocal/Memory/MemoryEmbedder.swift`, `Volocal/Memory/TimelineSearch.swift`, `Volocal/Memory/RecallBlock.swift`, `Volocal/Pipeline/VoicePipeline.swift` (M: the "not loaded" path goes), `Volocal/Tools/MemoryTool.swift`, `Volocal/Pipeline/VoicePipeline+MemoryTool.swift` (M: comments only), `Volocal/Settings/MemorySettingsView.swift` (M: the Search section goes), `Volocal/Debug/HarnessCommandsSearch.swift` (M: `download`, `remove`, `release` and `load` go, with the loading in `embed_probe` and the not-loaded error of `embed_dump`), `validation/t02.sh`, `validation/t03.sh`, `validation/t03-remote.sh` (M: the steps in section 5), `VolocalTests/TimelineSearchTests.swift` (M: lines 23-28, 204-208 and 413-433), `VolocalTests/RecallTests.swift` (M: lines 31-42, 175-179 and 519-526), `VolocalTests/MemoryToolTests.swift` (M: lines 227-231), `VolocalTests/WordPieceTests.swift` (M: lines 10-14, no load and free; lines 20-24, the changed signature), `VolocalTests/UIRegistryCompletenessTests.swift` (M: lines 111-115), `VolocalTests/Resources/control-manifest.json` (M: regenerated), `docs/ai/context-plan.md`, `docs/ai/initial-spec.md` (M: the lines in section 5).
- **Tests (Simulator):** the search model is among the required models; nothing frees it (memory warning, background, chat model load); a chat model is fitted beside it.
- **iPhone check (`validation/t02.sh`, the rewritten steps):** after launch, after a memory warning, after the background and after a chat model load the model is loaded and a memory search uses vectors. `validation/t03.sh` and `t03-remote.sh` run again, because their first step changes. `validation/f08.sh` and `validation/x01.sh` run again as they are. The run of `t02.sh` writes the search model's memory and speed again (`docs/ai/evidence/T02/`), with Volocal v3 loaded, and the two figures in section 5 are set from it.
- **Deps:** none.

### K01: the tool and the web source

- **Files:** `Volocal/Tools/KnowledgeTool.swift` (N: it takes its web source and its offline source as closures, as `MemoryTool` takes its own, `Volocal/Tools/MemoryTool.swift:12-26`), `Volocal/Knowledge/BraveSearch.swift` (N), `Volocal/Knowledge/PassageSplitter.swift` (N), `Volocal/App/NetworkGate.swift` (M: kind `search`), `Volocal/Memory/MemoryEmbedder.swift` and `Volocal/Memory/TimelineSearch.swift` (M: one call on the shared embedder that embeds a passage as stored text with a query's priority; the test stand-ins follow), `docs/ai/evidence/K01/calibration.json` (N: the web cut, with the search model's name and version) and `project.yml` (M: bundle it), `Volocal/Debug/HarnessCommandsKnowledge.swift` (N: `knowledge_run {query}`; set the key; point the web address at the stand-in, debug builds only), `Volocal/Debug/HarnessCommands.swift` (M: wire), `scripts/knowledge/brave-stub.py` (N), `validation/k01.sh` (N), tests `VolocalTests/KnowledgeToolTests.swift`, `BraveSearchTests.swift`, `PassageSplitterTests.swift` (N), `VolocalTests/NetworkGateTests.swift` (M: `search` joins the kinds at line 7).
- **Tests (Simulator):** the rendered definition equals the literal; each of the five cases returns exactly its JSON, with the web and the packs faked; "web works, no match" never touches the packs; every unreachable cause reaches the packs, an embedding call that throws among them; the line is never truncated; two calls in one step give two results in call order; a result text that starts "As of 2025, ..." is in the JSON unchanged; request shape, parsing and shaping (unusable snippets dropped, HTML tags and markdown marks taken out, passages under 20 or over 55 words dropped, sentences whole, at most 3); results come closest first and one under the cut is dropped, down to an empty `web` list; the cut is read from the bundled calibration file, and the file names the app's search model; the splitter fixture.
- **Test (iPhone, the real model, beside `WordPieceTests`):** the passage call gives the vector of the text as stored text (no query prefix), and it answers while idle work is stopped, where the stored-text call stops.
- **iPhone check (`validation/k01.sh`):** `knowledge_run` against the stand-in: a match, no match, and each unreachable cause (with no pack installed these end in the error line); a reply slower than the timeout falls back within it; with the network cut, no attempt is made. With a real key: one live question returns `web` with the answer first, and one question about a thing that does not exist returns an empty `web` list.
- **Deps:** K03's splitter fixture. K00: the search model is loaded and the embedder's calls have their new form.

### K02: offline search

- **Files:** `Volocal/Knowledge/KnowledgeStore.swift` (N: schema, copying a pack file's rows in and deleting them, articles, results), `Volocal/Knowledge/KnowledgeSearch.swift` (N: article stage, fusion, cut), `Volocal/Memory/TimelineSearch.swift` (M: the added parameters of section 5), `Volocal/Memory/TimelineStore.swift` (M: the two open options), `Volocal/Debug/HarnessCommandsKnowledge.swift` (M, after K01's merge: `knowledge_install {file}`, `knowledge_calibrate {questions}`, and the tool's offline source in `knowledge_run`), `scripts/knowledge/calibrate.py`, `questions.json` (N), `docs/ai/evidence/K02/calibration.json` (N, bundled), `project.yml` (M: bundle it), `validation/k02.sh` (N), tests `VolocalTests/KnowledgeSearchTests.swift`, `KnowledgeStoreTests.swift` (N).
- **The cut is fitted on the iPhone** from the app's own search (section 6), before the iPhone check.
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

- **Files:** `Volocal/Pipeline/VoicePipeline.swift` (M: register the tool after `memoryTool`), `Volocal/Tools/LookTool.swift` (M: not `final`), `Volocal/Tools/NativeToolCalling.swift` (M: the threshold of the offer `search_memory` + `knowledge_search`), `VolocalTests/Resources/knowledge-phrases.json` (N), `docs/ai/evidence/T04/call-calibration.json` (the existing table, new sets added) (N), `VolocalTests/Resources/vision/tortoise.png` (N: a public-domain photo from Wikimedia Commons for check 3; its source link and licence are recorded in `docs/ai/evidence/K05/`), `VolocalTests/KnowledgeCallThresholdTests.swift` (N), `VolocalTests/Resources/knowledge-tool-section.txt` (N) with its case in `VolocalTests/KnowledgeToolTests.swift` (M), `VolocalTests/ToolLoopTests.swift` (M: lines 407, 461 and 466), `validation/c03-budget.sh`, `validation/t04.sh`, `validation/t04-remote.sh` (M: the lines in section 10), `validation/k05.sh` (N), `docs/ai/initial-spec.md`, `docs/ai/context-plan.md`, `docs/ai/plan.md`, `docs/ai/gaps.md` (M: record the feature and correct the lines in section 10).
- **Order inside the item:** register and change `look`; measure the phrases on the phone and commit the table; set the constant from it; then review, tests and the iPhone check.
- **Tests (Simulator):** a `look` result does not end the tool rounds and the next pass offers the tools; the request a remote model gets on that pass carries the tools and nothing that forbids a call; after 3 rounds no tools are offered; the constant equals the value the rule gives on the committed table, and the condition for the three-tool offer holds on it; `threshold(for:)` gives it for `search_memory` + `knowledge_search` and gives the other offers what they have today; the tool section of the prompt equals the pinned file; the offered tools include `knowledge_search`.
- **iPhone check (`validation/k05.sh`):**
  0. Set up: the fixture pack is copied to the phone and installed (`knowledge_install`), and the key from `~/.config/tdsk` is set through the harness. The phone runs Volocal v4.
  1. A fact question the fixture pack covers returns `web` online (live Brave) and `offline` with results when the network is cut. A question no installed pack covers returns `{"source": "offline", "results": []}` with the network cut. With the network cut, the tools on offer still include `knowledge_search`. The network is cut with the app's existing offline switch (`OfflineGuard`), which the project's offline proof uses.
  2. One spoken fact question: the model calls `knowledge_search`, the result reaches it, and the reply says what the result says. The same turn is run once more with a remote model answering, with the same expectations.
  3. The contract's check 4, with its own phrase: with a photo of a tortoise as the camera's source, ask "How long do these live?". Expect `look`, then `knowledge_search`, then one spoken reply. The same turn is run once more with a remote model answering, with the same expectations.
  4. The checks of section 10 run again: `c03-budget.sh`, `t04.sh`, `t04-remote.sh`, `v04.sh`, `v06.sh`.
- **Deps:** K01, K02, K04.

### Definition of done, mapped

| # | Done when | Proven by |
|---|---|---|
| 1 | Each of the five cases returns exactly the JSON shown, with a test for each | K01 tests (all five); on the iPhone K01 (web cases, error) and K02 (offline cases) |
| 2 | Online returns `web`; offline returns `offline` or an empty list | K05 |
| 3 | Installing a pack makes its facts searchable; removing takes them away | K02's two-pack test, K04 tests and iPhone check (two real packs) |
| 4 | Settings: install the packs, filter the list of packs | K04 |
| 5 | Existing tests pass; only approved files are touched | `scripts/test-changed.sh` for the tests. For the files: the reviewer of each item compares the lane's `git diff --name-only` with section 9, and a file that is not on the list fails the review |

---

## 9. File list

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
| `Volocal/Tools/NativeToolCalling.swift` | K05: the call threshold of the offer `search_memory` + `knowledge_search` (0.99) |
| `VolocalTests/ToolLoopTests.swift`, `validation/c03-budget.sh`, `validation/t04.sh`, `validation/t04-remote.sh` | K05: the lines in section 10 |
| `Volocal/Memory/TimelineSearch.swift` | the added parameters on the two search branches (section 5); defaults keep memory search as it is. K00: the "embedder not loaded" result goes. K01: the passage call on the embedder's protocol |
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

---

## 10. What K05 changes in existing code and checks

| Where | Change |
|---|---|
| `Volocal/Tools/LookTool.swift:13, 18, 21` (comment `:5`) | `look` and both of its results are not `final` (section 2) |
| `VolocalTests/ToolLoopTests.swift:461, 466` | assert that a `look` result is not `final` |
| `VolocalTests/ToolLoopTests.swift:407` | `knowledge_search` is among the offered tools |
| `Volocal/Tools/NativeToolCalling.swift:40-53` | one more case, for `search_memory` + `knowledge_search`, with its measured value (0.99); the comment that calls the memory-only offer "the app's normal state" is corrected. The memory-only case and `VolocalTests/MemoryCallThresholdTests.swift` stay as they are |
| `validation/c03-budget.sh:146-171`, the case that fits a few turns into a prompt of 1,024 tokens | the tool section is longer by the `knowledge_search` definition, so the reply setting (`:149`) is lowered by that definition's token count (counted with the model's tokenizer) and the turns keep the room they have today; `:169` expects `["search_memory", "knowledge_search"]`; the comments at `:8` and `:150` are corrected |
| `validation/c03-budget.sh:186-195` (and its `# covers:` line, `:2`) | the tool section of the prompt equals `VolocalTests/Resources/knowledge-tool-section.txt`, the section with both definitions, pinned by a unit test the way `VolocalTests/MemoryToolTests.swift:604-610` pins the memory tool's. The old file and its test stay: they render the memory tool alone |
| `validation/t04.sh:134`, `validation/t04-remote.sh:116` | the enabled tools equal `["search_memory", "knowledge_search"]` |
| `validation/t04.sh:179-184` | takes its false-call phrase from K05's table at the threshold of the offer the turn has |
| `docs/ai/initial-spec.md:208-209, 230`, `docs/ai/context-plan.md:935` | the text on the threshold per offer, on `look` ending the rounds and on the `[mood:` at the end of the prompt of the pass after it is corrected |

**Run again as they are:** `validation/v04.sh` (its `look` turns, `:154-178`), `validation/v06.sh` (`:75`), and the lines `validation/t04.sh:138` and `validation/t04-remote.sh:122` ("every call the model made is `search_memory`", for a memory question).

**Prompt wording.** The definitions of the existing tools, the fixed text of the tool section and the mood instruction are not changed. The one new piece of prompt text is the `knowledge_search` definition, exactly as the task document gives it.
