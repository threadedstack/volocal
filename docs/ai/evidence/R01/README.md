# R01 evidence: SSE parser + RemoteOpenAIProvider

Code: `Volocal/LLM/SSEParser.swift`, `Volocal/LLM/RemoteOpenAIProvider.swift`, `LLMManager.remote` (`.remoteOnly` streams from the remote; R02 replaces the selection with the router), harness `set_remote`, `set_llm_mode`, `remote_cancel_after`, `state.llm.remote`.

## Runs (final code)
| Check | Where | Result |
|---|---|---|
| `SSEParserTests` (3), `RemoteProviderTests` (7: normal stream + request shape + think strip, openAI vs llama.cpp fields, 401/500 mapping, truncation, finish_reason without DONE, cancel closes socket < 500 ms, stall suspected/confirmed/recovered) | Simulator, then iPhone (`test-changed.sh --gate`: 197 tests on device after rebase onto f9cd1d3, 0 failures, 16 suites recorded) | pass |
| `validation/r01.sh` (`validate-changed.sh r01`) | iPhone 13 Pro Max, 96 s (validate-changed.sh --gate) | PASS |

## What r01.sh proved on the iPhone
- `plist.txt`: built app Info.plist has `NSAllowsArbitraryLoads => true` and `NSLocalNetworkUsageDescription`.
- Cleartext POST to `http://100.119.72.125:8080/v1` from the app: `turn-reply.json` ("Hello!"), `state.json` has `llm.backend="remote"` and `llm.remote` `outcome=ok tokens=9`; `connect-line.txt`: `[llm.remote] connect ms=728 ttft_ms=739 tokens=9 outcome=ok`; `server-post.log` shows the Mac llama-server processed the request.
- Cancel: `remote_cancel_after` cancelled with the reply in flight (`cancel-cmd.json`: streaming=true, 91 live tokens); `cancel-line.txt`: `[llm.remote] cancelled`; `server-after-cancel.log`: `stop: cancel task` (llama-server saw the client close).

## Notes
- The mid-stream stall watchdog (R3-13) is in the provider (`onStall`: suspected at 1.5 s, confirmed 1 s later, recovered) and unit-tested; R02 consumes it.
- Plan text says server log "POST"; this llama-server build logs `processing task` / `cancel task`, which the script greps.
