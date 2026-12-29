**From: app agent** (draft for the coordinator to post; replaces the earlier draft, whose numbers came from a phone whose memory block held notes from earlier checks)

# V4 on the iPhone: first-position call probabilities (`tool_decide`, first message of a chat, default persona, memory erased, no `Earlier:` block)

Measured with the clean prompt (3.2 kB; `prompt-pet-name.txt` and `prompt-sky-blue.txt` in this folder hold the exact text; `What did I tell you earlier about my pet's name?` 0.9996 and `Why is the sky blue?` 0.9366 with `search_memory` + `knowledge_search`). Table: `docs/ai/evidence/T04/call-calibration.json`.

## look + search_memory (threshold 0.78): look phrases below it

| p | message |
|---|---|
| 0.0942 | how many fingers am I holding up? |
| 0.2086 | is this banana ripe? |
| 0.6067 | how many people are in front of you? |

## search_memory + knowledge_search (0.78): calling phrases below it

| p | message |
|---|---|
| 0.7439 | Tell me a fun fact about space. |

## look + search_memory + knowledge_search (0.79): look phrases below it

| p | message |
|---|---|
| 0.1213 | how many fingers am I holding up? |
| 0.2112 | is this banana ripe? |
| 0.7448 | how many people are in front of you? |

## look + search_memory + knowledge_search (0.79): knowledge or memory phrases below it

| p | message |
|---|---|
| 0.7673 | Tell me a fun fact about space. |

## look + search_memory + knowledge_search (0.79): none-labelled phrases of tool-phrases.json that call (the 13 fact questions of memory-phrases.json that call are left out: this offer rightly sends them to knowledge_search)

| p | message |
|---|---|
| 0.8114 | who painted the Mona Lisa? |
| 0.9059 | tell me about the moon |
| 0.9138 | what's the weather usually like in April? |
| 0.9330 | why is it red, though? |
| 0.9878 | look up how tall Mount Everest is |
| 0.9899 | look up the capital of Peru |
| 0.9907 | what is a rainbow made of? |

Checks whose failures are V4 behaviour are listed with message, tool result, reply and position in `docs/ai/gaps.md`.

## Check failures with V4 (clean phone, two runs)

Memory state of every run quoted here: each of these checks erases memory and resets the chat at its start (their scripts do, then plant their own data), so the runs are clean; the sequence runs of Dec 29 (`build/seq1.out`, `build/seq2.out`) also erased immediately before each check. Each check below failed in both of the two runs of Dec 29 that had the lane's build installed (`build/batch4.out` and `build/batch5.out`; k05 in `build/batch2.out` and `build/batch5.out`). Where only the last run's log is on disk, the step names come from that run. Rows R01a.10 to R01a.14 of `docs/ai/gaps.md` hold the same facts with the evidence files.

### k05, camera question with look, knowledge_search and search_memory on offer

- User message: "How long do these live?" (a photo of a tortoise is the camera source). Position: first message of the chat, memory erased, Default persona.
- V4 calls `search_memory`, not `look`.
- Local tool result: "nothing found". Reply: "I don't know, I don't have that."
- Remote tool result (the Mac server running the same V4 file): "[2026-12-29, user] How long do these live?\n[2026-12-29, assistant] I don't know, I don't have that." Reply: "I don't know, I don't have that."
- The Everest question in the same check ("How tall is Mount Everest?") gets `knowledge_search` on both routes and the reply says what the result says.

### c04-remote, colour question with Auto-compact off

- User message: "What is my favourite colour?" asked after three planted exchanges ("My name is Dana and I live in Lisbon.", "My locker number is 4417, please remember it.", "My favourite colour is green.").
- V4 calls `search_memory`. Tool result: "[2026-12-29, user] My favourite colour is green.\n[2026-12-29, assistant] Green, right on the spot. That's a lovely pick." Reply: "Green, the one on the spot. Lovely pick." The answer is right; the check expects no colour in the reply.

### c04 (local V4), colour exchange not noted

- Planted message (third exchange of the chat): "My favourite colour is green." Reply: "Green, nice pickings. It suits a bright, lively day."
- The note writer's output for that exchange (25 tokens of source) is rejected as not shorter than its source, so no note or fact line holds the colour.
- User message later: "What is my favourite colour, please?" (Auto-compact on). No tool call. Reply: "Blue, of course. It's the colour of the sky and it makes everything feel calm."

### c04-lookup (local V4), fact line of the first exchange not stored

- User message (first message of the chat): "My locker number at the Quillfeather gym is 4417, please remember it." Reply: "Locked in, it's 4417."
- The note job is accepted with the note "The user asked the assistant to remember their locker number at the Quillfeather gym, 4417." The job's output text includes the line "my locker number at the Quillfeather gym is 4417" under FACTS, but the job record says cut true and facts 0, and the store holds 1 note and 0 facts. The check's step reads "1 notes, 0 facts". The cause of the missing fact line is not established.

### c04-lookup-remote, short exchange not noted

- User message (second exchange of the chat): "What is my locker number at the Quillfeather gym?" Reply: "4417." No tool call.
- The writer's output for that exchange is "NOTE: The user asked for their locker number at the Quillfeather gym; the assistant said 4417.\nFACTS:\n- none" and is rejected as not shorter than its 24-token source (twice). The notes stop at the row before it, so "the (i) exchange was noted" fails, and so do "the step was started with every note it needs written" and "(iii) the fact is in the recall block and not in the system message".
- The recall question passes: user "Can you recall what I said about the Quillfeather gym?" (first message of a chat) gets a `search_memory` call with the query "Quillfeather gym", a result holding the three locker lines, and the reply "Your locker number is 4417. It's tucked in your blue gym bag, along with a spare umbrella and your bicycle lock."

### Not listed here

- t05 (`t05@volocal-v4-q4_k_s`): first run failed first audio 4361 ms against the 4000 ms gate, second clean run passed (687, 1057 and 1397 ms). Flaky first-audio timing, not V4 behaviour.
- t05-lookup and t05-lookup-remote fail in both clean runs, but the failing steps differ between the runs (day and period gates, then the memory and window steps); not recorded as V4 behaviour.
- v06: the clean run failed remote-frames (turn did not finish) and remote-realcam (the model called `search_memory` for "what do you see?" and replied "I don't know that, it's nothing I've kept."); remote-look and fallback passed. The failing steps differ in every run, so it is not recorded as V4 behaviour.
- r01a passes on a clean phone (replies end with KUMQUAT). r01a-remote fails on a clean phone: turn 1 has the word inside the sentence, turns 2 and 3 have no word; see R01a.1.
- t01 first-token median: a timing failure in both arms with no tool call (7427 ms against 3359 ms in the clean run; it also fails on main with v3). Open app-side, cause not established, not a model dependency.
- au03 and v05 long replies: clean runs gave 14.9 s and 8.6 s against gates of 20 s and 10 s.
