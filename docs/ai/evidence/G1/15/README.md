# G1 #15: Ollama path of `scripts/mac-llm-server.sh`

Ledger row: R04 "Ollama path untested (install ollama and test it)". Ollama 0.40.6 is installed (`/usr/local/bin/ollama`, desktop app).

## Defects found by actually running the path
1. The old script ran `ollama pull` BEFORE `ollama serve`; the client talks to `OLLAMA_HOST`, so the pull could not succeed (`|| true` hid it).
2. The ollama branch was only reachable when `llama-server` was missing, so it could never be tested while llama.cpp was installed.
3. No alias: the phone's model name `local` did not exist on ollama.

## Changes
`scripts/mac-llm-server.sh`: new `VOLOCAL_LLM_BACKEND=auto|llama|ollama`; the ollama branch now starts its own `ollama serve` bound to `<tailnet-ip>:8080`, waits for `/api/version`, then `ollama pull qwen3:1.7b` and `ollama cp qwen3:1.7b local` (alias, so the phone config is identical for both backends). A pull failure stops the server and exits non-zero. `docs/ai/remote-server.md` updated.

## Commands and results
| Check | Command | Evidence |
|---|---|---|
| start | `VOLOCAL_LLM_BACKEND=ollama scripts/mac-llm-server.sh start` | `start.txt`: pulled qwen3:1.7b (1.4 GB), `copied 'qwen3:1.7b' to 'local'`, `ready http://100.119.72.125:8080/v1`, `/v1/models` lists `local:latest`, `qwen3:1.7b` |
| chat, non-stream | `curl .../v1/chat/completions` model `local` | `chat.json` (valid chat.completion; thinking model returned `reasoning`) ; `lifecycle.txt`: with `reasoning_effort:none` content `'Hello! 😊'` |
| chat, SSE | `curl -N ... stream:true` | `stream.txt`: 10 content deltas, final `finish_reason:"stop"`, `data: [DONE]` |
| lifecycle | stop / status-down (rc=1) / stop again / restart / start-while-running | `lifecycle.txt`: `stopped pid=52239`, `{"ok":false,...}`, `not running`, `already running pid=90719`; the desktop Ollama.app server (pid 3388, 11434) was untouched and the pid guard `is_ours` matched `ollama serve` |
| phone reaches ollama | `scripts/device.sh cmd fetch_model '{"url":"http://100.119.72.125:8080/v1/models","dest":"g115-models.json"}'` | `phone-fetch.json`: ok, 268 bytes on the iPhone = `curl ... | wc -c` (268) |
| tailnet | `tailscale ping iphone-13-pro-max` | `tailscale-ping.txt` (Tailscale on the Mac had been stopped mid-run; `tailscale up` restored it and the phone fetch then passed) |

The server was afterwards returned to the default llama-server backend (R04 state) and the device lock released.

## Why this completes the row
The ollama branch was run end to end (install present, serve, pull, alias, chat, SSE, stop/restart) and the iPhone itself fetched from it over Tailscale. The phone-side SSE chat client belongs to R02/R03 and is not part of this row. No Swift changed, so per the run-only-changed rule no XCTest suite is re-run.
