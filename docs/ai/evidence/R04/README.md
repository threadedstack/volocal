# R04 evidence: Mac LLM server script + SSE chaos proxy

Items: `scripts/mac-llm-server.sh`, `scripts/sse-chaos-proxy.py`, `docs/ai/remote-server.md`, ATS keys in `project.yml`.
No Swift logic was added, so there are no new unit tests; validation is Mac-side script behaviour plus phone-to-Mac reachability on the device.

## Commands and results
| Check | Command | Result / file |
|---|---|---|
| start installs/downloads/serves | `scripts/mac-llm-server.sh start` | llama.cpp already installed; Qwen3-1.7B-Q4_K_M (1056 MB) downloaded to `~/.cache/volocal-mac`; `ready http://100.119.72.125:8080/v1` (`mac-llm.log`) |
| status | `scripts/mac-llm-server.sh status` | `/v1/models` JSON, id `local`, n_ctx 4096 per slot (`status.txt`) |
| stop / status-down / stop-again / restart | see `status.txt` | `stopped pid=..`, `{"ok":false,...}` rc=1, `not running`, `ready` again, pid in `build/mac-llm.pid` |
| stop of a SIGSTOPped server | `kill -STOP $(cat build/mac-llm.pid); mac-llm-server.sh stop` | stopped cleanly (needed for R3-5 case c) |
| chat completion | `curl .../v1/chat/completions` | `chat.json` ("Hello! How can I assist you today?") |
| tailnet | `tailscale ping iphone-13-pro-max` | `tailscale-ping.txt`: pong via 192.168.0.10:41641 in 159 ms |
| phone reaches Mac server | `scripts/device.sh cmd fetch_model '{"url":"http://100.119.72.125:8080/v1/models","dest":"r04-models.json"}'` | `phone-fetch.json`: ok, 648 bytes on the iPhone, identical to the Mac-side `curl ... \| wc -c` (648). The first attempt, before the ATS keys, failed with NSURLErrorDomain -1022 (ATS), which is why the keys were added now. Test file deleted afterwards (`delete_dev_model`). |
| plist keys | `plutil -p .../Volocal.app/Info.plist` | `plist.txt`: NSAllowsArbitraryLoads true, NSLocalNetworkUsageDescription |
| chaos proxy, 5 faults | proxy on :8081 in front of :8080, `curl -N` | `curl-*.txt`, `proxy-*.log`: normal passes `[DONE]`; `--status 401` returns 401 JSON; `--cut-after-bytes 400` ends stream after 400 bytes with no `[DONE]`; `--reasoning-only` yields 60 `reasoning_content` deltas and 0 `content` deltas; `--stall-after-bytes 400` holds the socket silent until the client gives up (curl timeout rc=28; proxy logged `client closed during stall`) |

## Deviations from the plan
1. R03 `test_remote` does not exist yet; phone reachability was shown with the H01 `fetch_model` command instead. R03 will repeat it with `test_remote`.
2. The ATS decision belongs to R01 (plan line "Single ATS decision"); it was made here because the reachability proof is impossible without it. Same keys as the plan specifies.
3. `-c 8192` rather than 4096: with `--parallel 2` (R3-15) the context is divided per slot, so 8192 keeps 4096 per slot.
4. `--first-byte-delay-ms` and `--status 500` are implemented but were not separately curled (same code paths as the exercised ones); the on-device chaos matrix belongs to R02/P4-4.
5. The server is left running on the Mac (pid in `build/mac-llm.pid`); the app is installed and running on the phone (`wait_ready` ok).

## Review fixes
| # | Finding | Verdict | Resolution / evidence |
|---|---|---|---|
| 1 | start says ready when an orphan holds the port; stale pid; stop signals reused pid | REAL (major) | `start` now removes the stale pidfile and refuses (rc=1, lists the listener via lsof) if the port is busy; readiness loop checks `running()` before curl; `running()` also requires the pid's command to match llama-server/ollama (`is_ours`), so `stop` never signals an unrelated pid. Evidence: `orphan-start.txt` (pidfile removed while server up -> refused rc=1; server untouched, pidfile restored afterwards). |
| 2 | Byte offsets cannot build case (d) | REAL (major) | Added `--cut-after-chars/--stall-after-chars` (delta.content chars) and `--cut-after-events/--stall-after-events`, acting only on SSE event boundaries; docs recommend `--stall-after-chars 80`. Evidence: `curl-stall-chars.txt` + `proxy-chars.log` (stall fired at chars=85, text "Cats are known for their independent nature and love for play. They are often beloved", i.e. a full sentence delivered first; client then timed out rc=28), `curl-cut-chars.txt` (clean cut at 41 chars, no `[DONE]`), `curl-cut-abrupt.txt` (events=6, abrupt, curl rc=18). |
| 3 | Faults never exercised; phone->proxy not shown | REAL (minor) | `--status 500` (`curl-status500.txt`: HTTP 500), `--first-byte-delay-ms 4000` (`curl-delay-time.txt`: curl gave up at 3.03 s with no bytes), `--cut-abrupt` run. Phone fetch through proxy :8081 -> `phone-fetch-proxy.json` + `proxy-phone.log` (request logged by the proxy). The phone SSE POST and `test_remote` remain with R03/R01 (command does not exist yet). |
| 4 | Faults silently inert for non-stream; ollama fallback ignores alias | REAL (minor) | Proxy logs `fault not applicable (response is not a stream ...)` (`proxy-nonstream.log`). Ollama path now runs `ollama pull qwen3:1.7b` and documents that the phone model name must be `qwen3:1.7b`. Still untested (ollama not installed; llama-server used). |
| 5 | Info.plist tracked/generated, ATS opened early | PARTLY | Kept as-is deliberately (plan decision; yml and plist agree; the plist is tracked in this repo). Added a note in the plan's R01 plist bullet: keys already exist, R01 verifies with `plutil` and does not re-add. The local-network key is harmless for 100.x traffic. |

Note: Qwen3 streams thinking as `reasoning_content`; test requests used `chat_template_kwargs.enable_thinking=false` to get content.
Re-validated on device after fixes: `wait_ready` ok, `fetch_model` over the proxy ok. No Swift changed, so no unit tests to rerun.
