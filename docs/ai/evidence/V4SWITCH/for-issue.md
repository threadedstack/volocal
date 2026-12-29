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
