#!/usr/bin/env bash
# covers: Volocal/Debug/HarnessCommandsMatrix.swift Volocal/Debug/HarnessCommandsGGUF.swift Volocal/Debug/HarnessCommandsSampling.swift Volocal/Debug/HarnessCommandsLLM.swift Volocal/Debug/HarnessCommandsMood.swift Volocal/LLM/GGUFTemplateRenderer.swift Volocal/LLM/ChatTemplates.swift Volocal/LLM/LocalLlamaProvider.swift Volocal/LLM/LlamaContext.swift Volocal/LLM/ContextInitParams.swift Volocal/Models/ModelSelector.swift validation/golden/x05-render.json scripts/dev-models.json
# serial-audio
# X05 per-architecture matrix (plan R3-1) on the iPhone, for qwen35 (default model), gemma3, llama3.2, lfm2:
# golden render + first-token check, KV-type retry and q8_0-vs-f16 quality, prefix reuse / checkpoint parity,
# template control-token check (R3-22, incl. a wrong preset forced onto Gemma), mood compliance (30 prompts, with the
# local `[mood:` prefill), and a memory sample. Evidence -> docs/ai/evidence/X05/X05-<arch>-{render.txt,kv.json,prefix.json,compliance.json,memory.json}.
# Needs the device lock (VOLOCAL_LOCK_OWNER).
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
EV="$ROOT/docs/ai/evidence/X05"; mkdir -p "$EV/raw"
D=scripts/device.sh
RAW="$EV/raw"
DEF="$(python3 -I -c "import json;d=json.load(open('Volocal/Resources/model-catalog.json'));print(d['defaultID'].split('/')[-1])")"
# arch-key  file  (the default model is already on the phone; the others are the R3-1 dev models)
ARCHS=("qwen35|default|$DEF" "gemma3|dev/gemma-3-1b-it-Q4_K_M.gguf|gemma-3-1b-it-Q4_K_M.gguf" "llama|dev/Llama-3.2-1B-Instruct-Q4_K_M.gguf|Llama-3.2-1B-Instruct-Q4_K_M.gguf" "lfm2|dev/LFM2.5-1.2B-Instruct-Q4_K_M.gguf|LFM2.5-1.2B-Instruct-Q4_K_M.gguf")
c() { local n="$1"; shift; $D cmd "$@" > "$RAW/$n.json" 2>&1 || echo "  (command $n failed: $(head -c 200 "$RAW/$n.json"))"; }

$D deploy > "$RAW/deploy.log" 2>&1 || { echo "FAIL deploy"; exit 1; }
c 00-ready wait_ready '{"timeout":240}' 260
c 00-reset sentinel_clear '{}'
$D cmd list_dev_models > "$RAW/00-dev.json" 2>&1
for pair in "gemma3-1b|gemma-3-1b-it-Q4_K_M.gguf" "llama32-1b|Llama-3.2-1B-Instruct-Q4_K_M.gguf" "lfm25-1.2b|LFM2.5-1.2B-Instruct-Q4_K_M.gguf"; do
  grep -q "${pair#*|}" "$RAW/00-dev.json" || scripts/fetch-dev-models.sh "${pair%%|*}" > "$RAW/fetch-${pair%%|*}.txt" 2>&1
done
c 00-default select_model "{\"id\":\"$DEF\"}" 240
c 00-reset-chat reset_chat '{}'

# ---- Phase 1: probes that park the active (default) model: render, control tokens, KV types, KV quality --------------
MSG_CONT='{"messages":[{"role":"user","content":"U1"},{"role":"assistant","content":"<mood:happy>"}],"continueFinalAssistant":true,"addGenerationPrompt":false}'
MSG_BASE='{"messages":[{"role":"user","content":"U1"}]}'
for a in "${ARCHS[@]}"; do
  IFS='|' read -r arch path file <<<"$a"
  c "$arch-render" gguf_render "{\"model\":\"$path\"}"
  python3 -I - "$path" "$MSG_BASE" > "$RAW/$arch-base.args" <<'PY'
import json,sys; print(json.dumps({"model":sys.argv[1], **json.loads(sys.argv[2])}))
PY
  c "$arch-base" gguf_render "$(cat "$RAW/$arch-base.args")"
  python3 -I - "$path" "$MSG_CONT" > "$RAW/$arch-cont.args" <<'PY'
import json,sys; print(json.dumps({"model":sys.argv[1], **json.loads(sys.argv[2])}))
PY
  c "$arch-cont" gguf_render "$(cat "$RAW/$arch-cont.args")"
  c "$arch-select" gguf_select "{\"model\":\"$path\"}"
  c "$arch-kvq" kv_quality "{\"model\":\"$path\",\"maxTokens\":24}" 180
  c "$arch-q8" ctx_probe "{\"model\":\"$path\",\"promptTokens\":120,\"params\":{\"nCtx\":4096,\"cacheTypeK\":\"q8_0\",\"cacheTypeV\":\"q8_0\",\"flashAttn\":\"enabled\"}}" 180
  # V quantised without flash attention: llama.cpp refuses this context; the app's single retry must land on a working f16 context.
  c "$arch-retry" ctx_probe "{\"model\":\"$path\",\"promptTokens\":120,\"skipNormalize\":true,\"params\":{\"nCtx\":2048,\"cacheTypeK\":\"q8_0\",\"cacheTypeV\":\"q8_0\",\"flashAttn\":\"disabled\"}}" 180
done
# Negative control for the control-token check: a Gemma GGUF forced onto ChatML must be flagged.
c gemma3-forced-chatml gguf_select '{"model":"dev/gemma-3-1b-it-Q4_K_M.gguf","templateId":"chatml"}'

# ---- Phase 2: each model active: prefix reuse / checkpoint parity, mood compliance, memory ---------------------------
for a in "${ARCHS[@]}"; do
  IFS='|' read -r arch path file <<<"$a"
  if [ "$arch" != qwen35 ]; then c "$arch-select-model" select_model "{\"id\":\"$file\"}" 240; else c "$arch-select-model" select_model "{\"id\":\"$DEF\"}" 240; fi
  c "$arch-reset" reset_chat '{}'
  c "$arch-parity" llm_parity '{"maxTokens":24,"prompts":["Hi, my name is Sam. Say hello in one sentence.","What is a good name for a pet goldfish?","Tell me one fun fact about the moon."]}' 240
  c "$arch-compliance" mood_compliance '{"prefill":true,"consecutive":false,"count":30,"maxTokens":14}' 300
  c "$arch-memory" memory '{}'
  $D state > "$RAW/$arch-state.json" 2>&1
done
c 99-restore select_model "{\"id\":\"$DEF\"}" 240

# ---- Gates and evidence files ------------------------------------------------------------------------------------------
python3 -I - "$ROOT" "$EV" <<'PY'
import json, re, sys
root, ev = sys.argv[1], sys.argv[2]
raw = ev + "/raw"
gold = json.load(open(root + "/validation/golden/x05-render.json"))["archs"]
fails = []
def load(n):
    try:
        d = json.load(open(f"{raw}/{n}.json")); return d.get("result", d) if isinstance(d, dict) else d
    except Exception as e:
        return {"error": f"unreadable {n}: {e}"}
def check(c, m):
    print(("PASS " if c else "FAIL ") + m)
    if not c: fails.append(m)
def norm(s, bos):
    s = re.sub(r"Today Date: \d{1,2} \w{3} \d{4}", "Today Date: {DATE}", s)
    return s[len(bos):] if bos and s.startswith(bos) else s
for arch, g in gold.items():
    # 1. golden render + first token
    r = load(f"{arch}-render"); b = load(f"{arch}-base"); ct = load(f"{arch}-cont"); sel = load(f"{arch}-select")
    got = norm(r.get("prompt", ""), g["bos"])
    check(got == g["prompt"], f"{arch}: rendered prompt equals the golden")
    if g["firstToken"] == "bos":
        check(r.get("bosCount") == 1 and r.get("firstToken") == r.get("bosTokenID") and r.get("firstToken", -1) >= 0, f"{arch}: first token is the vocabulary BOS, exactly once (id {r.get('firstToken')})")
    else:
        check(r.get("bosCount") == 0 and r.get("firstToken") == g["firstTokenID"], f"{arch}: no BOS, first token is the control marker {g['firstTokenID']} (got {r.get('firstToken')})")
    open(f"{ev}/X05-{arch}-render.txt", "w").write(
        f"arch={arch} templateId={r.get('templateId')} source={r.get('source')} firstToken={r.get('firstToken')} bosTokenID={r.get('bosTokenID')} bosCount={r.get('bosCount')} tokenCount={r.get('tokenCount')}\n"
        f"markers={r.get('markers')} stops={r.get('stops')}\n--- rendered (thinking off) ---\n{r.get('prompt','')}\n--- golden ---\n{g['prompt']}\n"
        f"--- prefill (R3-21) ---\n{ct.get('prompt','')}\n")
    # prefill: the continued prompt is the generation prompt of the same conversation plus the prefill text, nothing after it
    base, cont = norm(b.get("prompt", ""), g["bos"]), norm(ct.get("prompt", ""), g["bos"])
    check(bool(base) and cont == base + "<mood:happy>", f"{arch}: prefilled prompt = generation prompt + '<mood:happy>' (R3-21)")
    # 2. R3-22 control-token check
    check(sel.get("ok") is True and sel.get("mismatch") is False and not sel.get("mismatched"), f"{arch}: control-token check passes for the auto-selected template ({sel.get('source')}, markers {sel.get('markers')})")
    check(r.get("ok", True) is not False and all(v == 1 for v in (r.get("markers") or {}).values()) and bool(r.get("markers")), f"{arch}: every control marker is exactly one token")
    # 3. KV types: q8_0 works, the refused combination retries to a working f16, q8 vs f16 quality
    q8, rt, kq = load(f"{arch}-q8"), load(f"{arch}-retry"), load(f"{arch}-kvq")
    qr, rr = q8.get("report", {}), rt.get("report", {})
    check(qr.get("cacheTypeK") == "q8_0" and qr.get("cacheTypeV") == "q8_0" and qr.get("retriedF16") is False and q8.get("decodeTokens", 0) > 0, f"{arch}: q8_0 KV with flash attention loads and decodes ({q8.get('decodeTokens')} tokens)")
    check(rr.get("retriedF16") is True and rr.get("cacheTypeV") == "f16" and rt.get("decodeTokens", 0) > 0, f"{arch}: V=q8_0 without FA is refused, one retry gives a working f16 context ({rt.get('decodeTokens')} tokens)")
    lcp, nf = kq.get("commonPrefixChars", -1), kq.get("f16Chars", 0)
    check(nf > 0 and kq.get("q8Chars", 0) > 0 and lcp >= min(12, nf) and "�" not in "".join(x.get("reply", "") for x in kq.get("runs", [])), f"{arch}: q8_0 KV reply agrees with f16 for {lcp} chars ({kq.get('f16Chars')}/{kq.get('q8Chars')} chars, identical={kq.get('identical')})")
    json.dump({"arch": arch, "q8_0": q8, "retry": rt, "quality": kq}, open(f"{ev}/X05-{arch}-kv.json", "w"), indent=1, sort_keys=True)
    # 4. prefix reuse / checkpoint parity
    pa = load(f"{arch}-parity"); st = load(f"{arch}-state")
    modes = pa.get("modes", [])
    want = "checkpoint" if pa.get("withReuse", {}).get("recurrent") else "seq_rm"
    check(pa.get("equal") is True and not pa.get("diffs"), f"{arch}: temp-0 replies with prefix reuse equal a full re-prefill")
    check(len(modes) >= 3 and modes[0] == "full" and all(m == want for m in modes[1:]), f"{arch}: turns 2.. reuse the prefix via {want} (modes {modes})")
    json.dump({"arch": arch, "parity": pa}, open(f"{ev}/X05-{arch}-prefix.json", "w"), indent=1, sort_keys=True)
    # 5. mood compliance (30 prompts, distinct moods)
    co = load(f"{arch}-compliance")
    check(co.get("turns") == 30 and co.get("tagPresentRate", 0) >= 0.95 and co.get("malformedSpoken", 1) == 0 and co.get("invalidNameRate", 1) <= 0.1 and co.get("distinctMoods", 0) >= 6,
          f"{arch}: mood compliance with prefill: tag rate {co.get('tagPresentRate')}, malformed {co.get('malformedSpoken')}, invalid names {co.get('invalidNameRate')}, distinct moods {co.get('distinctMoods')} (gate: >=0.95, 0, <=0.1, >=6)")
    json.dump(co, open(f"{ev}/X05-{arch}-compliance.json", "w"), indent=1, sort_keys=True)
    # 6. memory sample with this model resident (after the parity and compliance turns)
    me = load(f"{arch}-memory")
    check(me.get("components", {}).get("llm", 0) > 0 and 0 < me.get("footprintMB", 1e9) <= me.get("ceilingMB", 0) and me.get("windowPeakMB", 0) <= me.get("ceilingMB", 0),
          f"{arch}: memory sample: footprint {me.get('footprintMB')} MB, window peak {me.get('windowPeakMB')} MB, llm {me.get('components', {}).get('llm')} MB (ceiling {me.get('ceilingMB')} MB)")
    json.dump({"arch": arch, "loadedModel": st.get("llm", {}).get("loadedModel"), "memory": me}, open(f"{ev}/X05-{arch}-memory.json", "w"), indent=1, sort_keys=True)
# negative control: the wrong preset is detected
fc = load("gemma3-forced-chatml")
check(fc.get("ok") is False and bool(fc.get("mismatched")), f"gemma3 forced onto ChatML is flagged by the control-token check (mismatched {fc.get('mismatched')})")
sys.exit(1 if fails else 0)
PY
