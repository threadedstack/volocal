# R03 evidence: remote diagnostics (Test connection + model list)

Code: `Volocal/LLM/RemoteDiagnostics.swift` (config validation, `listModels` parsing `data[].id` and llama.cpp `meta.n_ctx`/`n_ctx_train`, `testConnection` with optional 1-token probe), `RemoteOpenAIProvider` (refuses to send while the Keychain key is unknown, `RemoteError.keyUnavailable`), `SettingsStore` (shared URL validation, `remoteConfigProblem`), harness `test_remote` / `list_remote_models`.

## Runs (final code)
| Check | Where | Result |
|---|---|---|
| `RemoteDiagnosticsTests` (8: ok + models + key header, 401, 404, non-model body, closed port, timeout, probe 500, config validation, key unavailable sends nothing, provider refusal, Ollama list) and the suites sharing the changed provider/loopback server (`RemoteProviderTests`, `HarnessTests`, `BargeGateTests`, `ModelResolverTests`, `UIRegistryCompletenessTests`) | Simulator, `test-changed.sh --sim` | pass (16 tests in the last run, 0 failures) |
| `validation/r03.sh` | iPhone 13 Pro Max, 154 s incl. build/deploy | PASS |

## What r03.sh proved on the iPhone
- `tailscale-status.txt`: Mac and iPhone both on the tailnet.
- `R03-test_remote.json`: `ok:true, modelCount:1, latencyMs:325` against `http://100.119.72.125:8080/v1`; `R03-list_remote_models.json`: `local`, `nCtx 4096`, `nCtxTrain 40960`.
- `R03-test_remote-dead.json` (port 9999): `ok:false, reason:network, error:"Remote server unreachable: ..."`. `R03-set_remote-bad.json`: `ftp://x` rejected with a scheme error.
- Through the Mac SSE chaos proxy (R04, transparent on :8081): `R03-test_remote-proxy.json` (list + 1-token completion probe ok), a streamed `remoteOnly` turn (`R03-turn-via-proxy.json`, `state-proxy.json` `llm.remote.outcome=ok`), `proxy-pass.log` shows the GET and POSTs; proxy `--status 401` on :8082: `R03-test_remote-401.json` `reason:http4xx`.
- `remote-test.log`: `[remote.test] ok=... latency_ms=... models=... reason=...` lines.

## Notes
- The Keychain-unavailable refusal is covered by Simulator unit tests only: a Keychain read failure cannot be induced on the device.
- 404 and request timeout are unit-tested on a loopback server (plan test list); on the device the failure classes shown are success, closed port, 401.
- Settings > Remote UI (error beside the key field, Test button) belongs to S04 (gaps row 34b).
