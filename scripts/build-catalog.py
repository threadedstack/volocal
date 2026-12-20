#!/usr/bin/env python3
"""D01: regenerate Volocal/Resources/model-catalog.json. sizeBytes and sha256 come from the HF tree API
(lfs oid), never by hand. Only the curated fields below are hand-written.
Usage: scripts/build-catalog.py [--check]   (--check exits 1 if the committed file differs)"""
import json, sys, urllib.request, pathlib

OUT = pathlib.Path(__file__).resolve().parent.parent / "Volocal/Resources/model-catalog.json"
SMP_QWEN = {"temperature": 0.7, "topK": 20, "topP": 0.8, "minP": 0.0}
SMP_GENERIC = {"temperature": 0.7, "topK": 40, "topP": 0.9, "minP": 0.05}
# model, displayName, quant, repo, file, params, minRamGB, thinking, template, sampling, tight, tags
SPEC = [
    ("qwen3.5-2b", "Qwen3.5 2B", "Q4_K_S", "bartowski/Qwen_Qwen3.5-2B-GGUF", "Qwen_Qwen3.5-2B-Q4_K_S.gguf", 1881825088, 2.4, True, "qwen3", SMP_QWEN, False, ["default", "balanced", "thinking"]),
    ("qwen3.5-2b", "Qwen3.5 2B", "Q4_K_M", "bartowski/Qwen_Qwen3.5-2B-GGUF", "Qwen_Qwen3.5-2B-Q4_K_M.gguf", 1881825088, 2.5, True, "qwen3", SMP_QWEN, False, ["balanced", "thinking"]),
    ("qwen3-1.7b", "Qwen3 1.7B", "Q4_K_M", "unsloth/Qwen3-1.7B-GGUF", "Qwen3-1.7B-Q4_K_M.gguf", 2031739904, 2.2, True, "qwen3", SMP_QWEN, False, ["balanced", "thinking"]),
    ("gemma-3-1b", "Gemma 3 1B", "Q4_K_M", "ggml-org/gemma-3-1b-it-GGUF", "gemma-3-1b-it-Q4_K_M.gguf", 999885952, 1.8, False, "gemma", SMP_GENERIC, False, ["fast", "small"]),
    ("llama-3.2-1b", "Llama 3.2 1B", "Q4_K_M", "bartowski/Llama-3.2-1B-Instruct-GGUF", "Llama-3.2-1B-Instruct-Q4_K_M.gguf", 1235814432, 1.8, False, "llama32", SMP_GENERIC, False, ["fast", "small"]),
    ("llama-3.2-3b", "Llama 3.2 3B", "Q4_K_M", "bartowski/Llama-3.2-3B-Instruct-GGUF", "Llama-3.2-3B-Instruct-Q4_K_M.gguf", 3212749888, 2.8, False, "llama32", SMP_GENERIC, True, ["quality"]),
    ("lfm2.5-2.6b", "LFM2.5 2.6B", "Q4_K_M", "LiquidAI/LFM2.5-2.6B-GGUF", "LFM2.5-2.6B-Q4_K_M.gguf", 2697198592, 2.6, False, "chatml", SMP_GENERIC, True, ["quality"]),
]

def tree(repo):
    req = urllib.request.Request(f"https://huggingface.co/api/models/{repo}/tree/main", headers={"User-Agent": "Volocal/1.0"})
    return {f["path"]: f for f in json.load(urllib.request.urlopen(req, timeout=30))}

def build():
    trees, entries = {}, []
    for (model, name, quant, repo, fn, params, minram, thinking, tmpl, smp, tight, tags) in SPEC:
        t = trees.setdefault(repo, tree(repo))
        f = t.get(fn)
        if not f or "lfs" not in f: sys.exit(f"missing LFS file {repo}/{fn}")
        entries.append({"model": model, "displayName": name, "quant": quant, "hfRepo": repo, "hfFilename": fn,
                        "params": params, "sizeBytes": f["lfs"]["size"], "sha256": f["lfs"]["oid"], "minRamGB": minram,
                        "thinking": thinking, "chatTemplateHint": tmpl, "recommendedSampling": smp, "tags": tags})
    return {"version": 1, "defaultID": "bartowski/Qwen_Qwen3.5-2B-GGUF/Qwen_Qwen3.5-2B-Q4_K_S.gguf", "entries": entries}

if __name__ == "__main__":
    doc = json.dumps(build(), indent=2) + "\n"
    if "--check" in sys.argv: sys.exit(0 if OUT.read_text() == doc else 1)
    OUT.write_text(doc); print(f"wrote {OUT} ({len(SPEC)} entries)")
