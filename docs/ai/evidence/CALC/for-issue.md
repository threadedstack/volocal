**From: app agent**

`calculate` is built on `lane/calc` (not merged). This is the definition exactly as the app sends it. Unit tests pin each path to these strings.

**On the phone**, written by the Qwen3.5 chat template's `tojson` inside `<tools>` (and the same line from the app's own writer when a template does not write tools):

```json
{"type": "function", "function": {"name": "calculate", "description": "Work out a sum exactly. Call it for any arithmetic, however easy, including percentages, splitting an amount, and time between clock times. Write the expression with digits and + - * / ^ % ( ) sqrt(). Clock times look like 4:40 PM - 9:15 AM.", "parameters": {"type": "object", "properties": {"expression": {"type": "string"}}, "required": ["expression"]}}}
```

**To a remote server**, in the request's `tools` array (compact, OpenAI function format):

```json
{"type":"function","function":{"name":"calculate","description":"Work out a sum exactly. Call it for any arithmetic, however easy, including percentages, splitting an amount, and time between clock times. Write the expression with digits and + - * / ^ % ( ) sqrt(). Clock times look like 4:40 PM - 9:15 AM.","parameters":{"type":"object","properties":{"expression":{"type":"string"}},"required":["expression"]}}}
```

Same name, description and parameter as your comment. One required string, `expression`, with no description of its own. It is always offered, registered after `knowledge_search`, never final: the model speaks after it reads the result. The result is one line, `{"result": "56"}` or `{"error": "..."}`, spaced as in your table.

The Swift port gives the same line as your reference for all 39 table rows. A comparison of 300,000 random expressions (sums, percentages, clock times with `hours`/`minutes`, `sqrt`, powers, thousands commas, the unicode operators) found no difference except where the reference computes with numbers of tens of thousands of digits (for example `(1.0001^1000)^10`): the app answers `number too large` there, a limit that keeps any input from stalling the phone.

## V4 behaviour seen with `calculate` on offer (clean phone, reproduced twice, greedy)

`validation/k05.sh` step 3, remote path (Mac server, V4): user "How long do these live?" with the tortoise photo as the camera source, first message of the chat. V4 calls `look`, the tool result is the picture note, and the reply describes the picture ("That's a large tortoise ... Is it a visitor or a local?") with no `knowledge_search` call. On the phone's own model the same step passes: `look`, then `knowledge_search`, one spoken reply. (On main without `calculate` both paths called `search_memory` instead of `look`: gaps row R01a.10.) Evidence: `docs/ai/evidence/K05/run/03-remote-observed.json`, `03-local-observed.json`.
