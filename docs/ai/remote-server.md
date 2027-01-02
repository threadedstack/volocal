# Remote LLM server (Mac over Tailscale)

The phone runs all AI locally; a remote LLM is optional and always falls back to local. For development the
Mac serves an OpenAI-compatible endpoint with `llama-server` (llama.cpp).

## `scripts/mac-llm-server.sh start|stop|status|restart`
- `start`: installs `llama.cpp` with brew if `llama-server` is missing (falls back to `ollama serve` if only ollama exists),
  downloads Volocal v5 (`volocal-v5-Q4_K_S.gguf`, from the GitHub release `volocal-v5`) and its vision projector
  (`mmproj-Qwen_Qwen3.5-2B-f16.gguf`, from `bartowski/Qwen_Qwen3.5-2B-GGUF`), each from its own URL, resumable and
  sha256-verified, to `~/.cache/volocal-mac`, then runs
  `llama-server -m <gguf> --mmproj <projector> --host <tailnet IPv4> --port 8080 --alias local -c 8192 --jinja --parallel 2 --cache-prompt`
  in the background. `-c 8192` over 2 slots gives 4096 tokens per slot. Waits until `/v1/models` answers.
- Files: pid `build/mac-llm.pid`, log `build/evidence/mac-llm.log`.
- `stop` sends SIGCONT first so a SIGSTOPped server (first-token-timeout test) still terminates, then TERM, then KILL.
- `status` prints the `/v1/models` JSON (exit 1 with `{"ok":false,...}` when down).
- Env: `VOLOCAL_LLM_HOST` (default `tailscale ip -4`, else `100.119.72.125`), `VOLOCAL_LLM_PORT`, `VOLOCAL_LLM_GGUF`,
  `VOLOCAL_LLM_ALIAS`, `VOLOCAL_LLM_CTX`, `VOLOCAL_LLM_MMPROJ` (a projector path, or `none`). The projector is on by
  default; `VOLOCAL_LLM_GGUF` alone starts without one. `VOLOCAL_LLM_PROFILE=perception` serves perception mode's model instead of V5: the trained `volocal-9b-v1` Q4_K_M
  (release `volocal-9b-v1` on threadedstack/volocal, cached as `~/.cache/volocal-mac/volocal-9b-v1-Q4_K_M.gguf`, 5629108800 bytes, sha256
  `ad67e04f732f3398a1e3974875ded3360baed294b01ea906be3b9dcb917cc63e`). Because of GitHub's 2 GB limit the release holds three pieces; the script
  downloads each (resumable), checks its sha256, joins them in order, checks the joined sha256 and removes the pieces:
  `part-aa` 1992294400 bytes `4936fc869ce9d0aba7ee1f3052f25d25ab320d3cf5920f5a40cb1729f296f213`, `part-ab` 1992294400 bytes
  `4648dcee5769ea8179d00bdac3a792a86c1e634c814885401b65ee33fe78b941`, `part-ac` 1644520000 bytes
  `29249fe428e4ad5f29f648ed7f08889be5564ed699f818aba24ec42498d2018c`. A joined file already in the cache is used once it verifies (the `.verified` marker
  keeps later starts from re-hashing). The projector is the stock `mmproj-Qwen_Qwen3.5-9B-f16.gguf` (`bartowski/Qwen_Qwen3.5-9B-GGUF`, 918165952 bytes,
  sha256 `97f420245a85ce129bb764e86a5e21e27d782fe6d6056c6839b9c5fdb8f38289`). It starts with a 32,768 context
  in two slots (`VOLOCAL_LLM_CTX` still overrides it), the same host, port and alias; unset, the V5 profile starts exactly as before. The server uses the chat template inside the GGUF (`--jinja`,
  no template override).
- Phone settings: base URL `http://100.119.72.125:8080/v1`, model `local`, no API key.
  Cleartext HTTP is permitted by `NSAllowsArbitraryLoads` in `project.yml` (tailnet traffic is WireGuard-encrypted).

## `scripts/sse-chaos-proxy.py` (fault injection for R02 device cases, plan R3-5)
Stdlib-only proxy: `--listen-host 100.119.72.125 --listen-port 8081 --upstream http://100.119.72.125:8080`, plus one fault:

| Flag | Effect | Expected app reason |
|---|---|---|
| `--status 401\|500` | every request answered with that status | `http4xx` / `http5xx` |
| `--first-byte-delay-ms N` | delay before forwarding a chat request | `timeout` |
| `--cut-after-bytes K` | forward K body bytes, end stream cleanly without `[DONE]` (`--cut-abrupt`: drop socket) | `truncated` |
| `--cut-after-chars N` / `--cut-after-events N` | same, but counted in `delta.content` characters / complete SSE events and cut on an event boundary | `truncated` |
| `--stall-after-chars N` / `--stall-after-events N` | same trigger, then stall. For R3-5 case (d) use `--stall-after-chars 80` (first sentence already sent, so `[tts] start seg=0` precedes `[route] fallback reason=midstream`) | `midstream` |
| `--stall-after-bytes K` (raw offset, cuts mid-line; prefer chars) | forward K bytes then stay silent, socket open (up to 120 s) | `midstream` |
| `--reasoning-only` | rewrite `delta.content` to `delta.reasoning_content` | reasoning budget (8 s) |

Faults other than `--status` apply only to streamed chat responses; a non-stream response logs `fault not applicable`.
Ollama backend (`VOLOCAL_LLM_BACKEND=ollama`, or automatic when llama-server is missing): a separate `ollama serve` binds the tailnet IP:port and serves `qwen3:1.7b`, a different, untuned model that takes no pictures; it pulls it once and aliases it as `local` (`ollama cp`), so the phone model name `local` works with either backend.

Point the phone at port 8081 for the chaos run (`set_remote`), port 8080 for the normal case. Case (c) alternative:
`kill -STOP $(cat build/mac-llm.pid)` then `kill -CONT`. Every request and injected fault is logged to stderr with a monotonic ms stamp.
