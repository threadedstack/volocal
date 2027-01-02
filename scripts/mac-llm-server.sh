#!/usr/bin/env bash
# Mac-side OpenAI-compatible LLM server for the phone's remote mode (R04).
# Usage: scripts/mac-llm-server.sh start|stop|status|restart
# Env:   VOLOCAL_LLM_HOST (default: this Mac's tailnet IPv4, else 100.119.72.125)
#        VOLOCAL_LLM_PORT (default 8080)   VOLOCAL_LLM_GGUF (path to a GGUF, skips download)
#        VOLOCAL_LLM_BACKEND (auto|llama|ollama, default auto: llama-server if installed, else ollama)
#        VOLOCAL_LLM_ALIAS (default "local")  VOLOCAL_LLM_CTX (default 8192, split across 2 slots)
#        VOLOCAL_LLM_MMPROJ (path to a vision projector GGUF; "none" = start without one; default: the
#        Qwen3.5 2B projector, which pairs with Volocal v5; downloaded and sha256-verified). Images need
#        llama-server (the Ollama path serves text only and says so, and runs qwen3:1.7b, an untuned model).
#        VOLOCAL_LLM_PROFILE (unset = the V5 profile above; "perception" = perception mode's model: the trained volocal-9b-v1 Q4_K_M
#        (release volocal-9b-v1, three pieces joined) with the stock Qwen3.5-9B F16 vision projector, 32768 context in 2 slots; same host, port and alias). VOLOCAL_LLM_CTX still overrides the context.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# One server serves every worktree (port 8080), so its pidfile and log live in the main repo's build dir,
# never in a lane that may be deleted or that other lanes' checks cannot see.
MAIN="$(git -C "$ROOT" worktree list --porcelain | awk '/^worktree /{print $2; exit}')"
# A server on a non-default port (tests that need a second one) gets its own pidfile and log.
PORT="${VOLOCAL_LLM_PORT:-8080}"
SFX=""; [ "$PORT" = 8080 ] || SFX="-$PORT"
PIDFILE="$MAIN/build/mac-llm$SFX.pid"
LOG="$MAIN/build/evidence/mac-llm$SFX.log"
mkdir -p "$MAIN/build/evidence"
CACHE="$HOME/.cache/volocal-mac"
MODEL_URL="https://github.com/threadedstack/volocal/releases/download/volocal-v5/volocal-v5-Q4_K_S.gguf"
FILE="volocal-v5-Q4_K_S.gguf"
FILE_SHA="6bd9e236caeb7b7244accd440f5a5a644d2a5fe796f8f61443f36241b4820679"
PROJ_URL="https://huggingface.co/bartowski/Qwen_Qwen3.5-2B-GGUF/resolve/main/mmproj-Qwen_Qwen3.5-2B-f16.gguf"
PROJ_FILE="mmproj-Qwen_Qwen3.5-2B-f16.gguf"
PROJ_SHA="044a0ea136cca70711ae16e23b24d754b44eab6f2462d187aee4d7c7a9503d36"
DEFAULT_CTX=8192
case "${VOLOCAL_LLM_PROFILE:-}" in
  "") ;;
  perception)
    # the trained 9B ships as three pieces (GitHub's 2 GB per-file limit): fetched, checked, joined into one cache file
    REL="https://github.com/threadedstack/volocal/releases/download/volocal-9b-v1"
    FILE="volocal-9b-v1-Q4_K_M.gguf"
    FILE_SHA="ad67e04f732f3398a1e3974875ded3360baed294b01ea906be3b9dcb917cc63e"
    PIECES=("$FILE.part-aa 4936fc869ce9d0aba7ee1f3052f25d25ab320d3cf5920f5a40cb1729f296f213"
            "$FILE.part-ab 4648dcee5769ea8179d00bdac3a792a86c1e634c814885401b65ee33fe78b941"
            "$FILE.part-ac 29249fe428e4ad5f29f648ed7f08889be5564ed699f818aba24ec42498d2018c")
    PROJ_URL="https://huggingface.co/bartowski/Qwen_Qwen3.5-9B-GGUF/resolve/main/mmproj-Qwen_Qwen3.5-9B-f16.gguf"
    PROJ_FILE="mmproj-Qwen_Qwen3.5-9B-f16.gguf"
    PROJ_SHA="97f420245a85ce129bb764e86a5e21e27d782fe6d6056c6839b9c5fdb8f38289"
    DEFAULT_CTX=32768 ;;
  *) echo "unknown VOLOCAL_LLM_PROFILE '${VOLOCAL_LLM_PROFILE}' (use perception, or leave it unset)" >&2; exit 2 ;;
esac
ALIAS="${VOLOCAL_LLM_ALIAS:-local}"
CTX="${VOLOCAL_LLM_CTX:-$DEFAULT_CTX}"
mkdir -p "$ROOT/build/evidence" "$CACHE"

tailnet_ip() {
  local ip=""
  for ts in tailscale /usr/local/bin/tailscale /Applications/Tailscale.app/Contents/MacOS/Tailscale; do
    if command -v "$ts" >/dev/null 2>&1; then ip=$("$ts" ip -4 2>/dev/null | head -1 || true); [ -n "$ip" ] && break; fi
  done
  echo "${ip:-100.119.72.125}"
}
HOST="${VOLOCAL_LLM_HOST:-$(tailnet_ip)}"

# true only if the pidfile pid is alive AND is a llama-server/ollama process (guards against pid reuse)
is_ours() { ps -p "$1" -o command= 2>/dev/null | grep -Eq 'llama-server|ollama'; }
running() { [ -f "$PIDFILE" ] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null && is_ours "$(cat "$PIDFILE")"; }
port_busy() { nc -z -G 2 "$HOST" "$PORT" >/dev/null 2>&1; }

# verify_sha <path> <sha256>: hashes once; a marker keyed by size+mtime skips the hash on later starts.
verify_sha() {
  local path="$1" want="$2" key marker
  key="$(stat -f '%z-%m' "$path")"; marker="$path.verified"
  if [ -f "$marker" ] && [ "$(cat "$marker")" = "$want $key" ]; then return 0; fi
  local got; got="$(shasum -a 256 "$path" | awk '{print $1}')"
  if [ "$got" != "$want" ]; then rm -f "$path" "$marker"; echo "$(basename "$path") sha256 mismatch ($got); removed, rerun to download again" >&2; exit 1; fi
  echo "$want $key" > "$marker"
}

# join_pieces <path>: downloads each piece (resumable), checks its sha256, joins them into <path> (via .part, so an
# interrupted join is never taken for the file), then removes the pieces. verify_sha on the joined file follows.
join_pieces() {
  local path="$1" dir entry name sha
  dir="$(dirname "$path")"
  for entry in "${PIECES[@]}"; do
    name="${entry% *}"; sha="${entry#* }"
    if [ ! -s "$dir/$name" ] || [ -f "$dir/$name.part" ]; then
      echo "downloading $name to $dir" >&2
      curl -fL -sS -C - --retry 5 -o "$dir/$name.part" "$REL/$name" >&2
      mv "$dir/$name.part" "$dir/$name"
    fi
    verify_sha "$dir/$name" "$sha"
  done
  rm -f "$path.part"
  for entry in "${PIECES[@]}"; do cat "$dir/${entry% *}" >> "$path.part"; done
  mv "$path.part" "$path"
  for entry in "${PIECES[@]}"; do rm -f "$dir/${entry% *}" "$dir/${entry% *}.verified"; done
}

ensure_model() {
  if [ -n "${VOLOCAL_LLM_GGUF:-}" ]; then echo "$VOLOCAL_LLM_GGUF"; return; fi
  local path="$CACHE/$FILE"
  if [ -n "${PIECES+x}" ] && [ ! -s "$path" ]; then join_pieces "$path"; fi
  if [ ! -s "$path" ] || [ -f "$path.part" ]; then
    echo "downloading $FILE to $CACHE" >&2
    curl -fL -sS -C - --retry 5 -o "$path.part" "$MODEL_URL" >&2
    mv "$path.part" "$path"
  fi
  verify_sha "$path" "$FILE_SHA"
  echo "$path"
}

# Prints the projector path, or nothing for "none". Downloads and verifies the default one.
ensure_mmproj() {
  case "${VOLOCAL_LLM_MMPROJ:-}" in
    none) return ;;
    "") ;;
    *) echo "$VOLOCAL_LLM_MMPROJ"; return ;;
  esac
  # a custom model (VOLOCAL_LLM_GGUF) without its own projector gets none: the default one pairs with the profile's own model only
  if [ -n "${VOLOCAL_LLM_GGUF:-}" ]; then return; fi
  local path="$CACHE/$PROJ_FILE"
  if [ ! -s "$path" ] || [ -f "$path.part" ]; then
    echo "downloading $PROJ_FILE to $CACHE" >&2
    curl -fL -sS -C - --retry 5 -o "$path.part" "$PROJ_URL" >&2
    mv "$path.part" "$path"
  fi
  verify_sha "$path" "$PROJ_SHA"
  echo "$path"
}

start() {
  if running; then echo "already running pid=$(cat "$PIDFILE")"; status; return; fi
  local model
  rm -f "$PIDFILE"
  if port_busy; then
    echo "port $PORT is already in use by an untracked process (pidfile missing); not starting" >&2
    echo "kill it or set VOLOCAL_LLM_PORT" >&2
    exit 1
  fi
  local backend="${VOLOCAL_LLM_BACKEND:-auto}"
  if [ "$backend" = ollama ]; then
    command -v ollama >/dev/null 2>&1 || { echo "installing ollama via brew" >&2; brew install ollama >&2 || true; }
  elif ! command -v llama-server >/dev/null 2>&1 && [ "$backend" = auto ]; then
    echo "installing llama.cpp via brew" >&2
    brew install llama.cpp >&2 || true
  fi
  if [ "$backend" != ollama ] && command -v llama-server >/dev/null 2>&1; then
    model="$(ensure_model)"
    local proj args=(); proj="$(ensure_mmproj)"
    [ -n "$proj" ] && args=(--mmproj "$proj")
    : > "$LOG"
    nohup llama-server -m "$model" ${args[@]+"${args[@]}"} --host "$HOST" --port "$PORT" --alias "$ALIAS" \
      -c "$CTX" --jinja --parallel 2 --cache-prompt >> "$LOG" 2>&1 &
    echo $! > "$PIDFILE"
  elif command -v ollama >/dev/null 2>&1; then
    echo "note: the Ollama path serves qwen3:1.7b, a different, untuned model, and text only; images and Volocal v5 need llama-server (brew install llama.cpp)" >&2
    # a separate `ollama serve` bound to HOST:PORT (shares ~/.ollama/models with any desktop instance on 11434)
    export OLLAMA_HOST="$HOST:$PORT"
    : > "$LOG"
    nohup ollama serve >> "$LOG" 2>&1 &
    echo $! > "$PIDFILE"
    for _ in $(seq 1 60); do
      running || { echo "ollama exited; see $LOG" >&2; tail -20 "$LOG" >&2; rm -f "$PIDFILE"; exit 1; }
      curl -sf --max-time 2 "http://$HOST:$PORT/api/version" >/dev/null 2>&1 && break
      sleep 1
    done
    # the pull needs the server up (the client talks to OLLAMA_HOST); then alias it so the phone's model name "local" works as with llama-server
    ollama pull qwen3:1.7b >&2 || { echo "ollama pull failed" >&2; stop; exit 1; }
    ollama cp qwen3:1.7b "$ALIAS" >&2 || true
  else
    echo "neither llama-server nor ollama available" >&2; exit 1
  fi
  for _ in $(seq 1 120); do
    if ! running; then echo "server exited; see $LOG" >&2; tail -20 "$LOG" >&2; rm -f "$PIDFILE"; exit 1; fi
    if curl -sf --max-time 2 "http://$HOST:$PORT/v1/models" >/dev/null 2>&1; then echo "ready http://$HOST:$PORT/v1"; status; return 0; fi
    sleep 1
  done
  echo "timed out waiting for server; see $LOG" >&2; exit 1
}

stop() {
  if running; then
    local pid; pid="$(cat "$PIDFILE")"
    kill -CONT "$pid" 2>/dev/null || true   # a SIGSTOPped process ignores SIGTERM
    kill "$pid" 2>/dev/null || true
    for _ in $(seq 1 20); do kill -0 "$pid" 2>/dev/null || break; sleep 0.25; done
    kill -9 "$pid" 2>/dev/null || true
    echo "stopped pid=$pid"
  else
    echo "not running"
  fi
  rm -f "$PIDFILE"
}

status() {
  local out
  if out=$(curl -sf --max-time 3 "http://$HOST:$PORT/v1/models"); then
    echo "$out"
  else
    echo "{\"ok\":false,\"error\":\"no response from http://$HOST:$PORT/v1/models\"}"; return 1
  fi
}

case "${1:-}" in
  start) start ;;
  stop) stop ;;
  status) status ;;
  restart) stop; start ;;
  logpath) echo "$LOG" ;;
  *) echo "usage: $0 start|stop|status|restart" >&2; exit 2 ;;
esac
