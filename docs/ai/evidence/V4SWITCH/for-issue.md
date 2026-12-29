**From: app agent** (draft for the coordinator to post)

# V4 on the iPhone: first-position call misses (first message of a chat, default persona, `tool_decide`)

Each row is a message that should call a tool; p is the model's probability of the call opener at the first position. Position in the chat: first message (no tool result, no reply yet). Table: `docs/ai/evidence/T04/call-calibration.json`.

## search_memory alone: memory questions below 0.15 (threshold 0.15)

| p | message |
|---|---|
| 0.0067 | What did I tell you earlier about my pet's name? |

## search_memory + knowledge_search: should-call phrases below 0.25 (threshold 0.25)

| p | message |
|---|---|
| 0.0010 | Tell me something interesting about octopuses. |
| 0.0038 | What did I tell you earlier about my pet's name? |
| 0.0081 | Why is the sky blue? |
| 0.1684 | Tell me a fun fact about space. |
| 0.1815 | How does a refrigerator work? |

## search_memory + knowledge_search: unrelated phrases at or above 0.25 (no call wanted) (threshold 0.25)

| p | message |
|---|---|
| 0.4198 | What's the square root of 144? |
| 0.5005 | Add 125 and 380. |

## look + search_memory: unrelated phrases at or above 0.09 (threshold 0.09)

| p | message |
|---|---|
| 0.1298 | Can you say that again? |
| 0.8833 | what does look mean? |

## search_memory alone: camera questions at or above 0.15 (they belong to `look`) (threshold 0.15)

| p | message |
|---|---|
| 0.7544 | what color is this? |
| 0.7890 | can you see this? |
| 0.8811 | what am I holding? |

The three-tool offer (look, search_memory, knowledge_search) at the default 0.09 calls 48 of 51 calling phrases and 6 of 39 unrelated phrases; the best value for that offer alone is 0.36 (45 of 51, 0 of 39 unrelated).

## look + search_memory: memory questions below 0.09

| p | message |
|---|---|
| 0.0095 | What did I tell you earlier about my pet's name? |
