#!/usr/bin/env python3
"""D01: regenerate Volocal/Resources/model-catalog.json. sizeBytes and sha256 come from the HF tree API
(lfs oid), never by hand. Only the curated fields below are hand-written.
Usage: scripts/build-catalog.py [--check]   (--check exits 1 if the committed file differs)"""
import json, re, struct, sys, urllib.request, pathlib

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

WANTED = ("block_count", "embedding_length", "attention.head_count", "attention.head_count_kv", "attention.key_length",
          "attention.value_length", "full_attention_interval", "ssm.state_size", "ssm.inner_size", "ssm.conv_kernel",
          "ssm.group_count", "shortconv.l_cache", "context_length")
SCALAR = {0: "<B", 1: "<b", 2: "<H", 3: "<h", 4: "<I", 5: "<i", 6: "<f", 7: "<B", 10: "<Q", 11: "<q", 12: "<d"}

def head(repo, fn, nbytes=48 << 20):
    req = urllib.request.Request(f"https://huggingface.co/{repo}/resolve/main/{fn}", headers={"User-Agent": "Volocal/1.0", "Range": f"bytes=0-{nbytes - 1}"})
    return urllib.request.urlopen(req, timeout=120).read()

def geometry(repo, fn):
    """Architecture facts for the D05 memory estimator, parsed from the GGUF header with the same rules as
    Volocal/Models/ModelGeometry.swift (keep the two in step)."""
    b = head(repo, fn); pos = 0
    def take(fmt):
        nonlocal pos
        v = struct.unpack_from(fmt, b, pos); pos += struct.calcsize(fmt); return v[0]
    def string():
        nonlocal pos
        n = take("<Q"); v = b[pos:pos + n].decode("utf8", "replace"); pos += n; return v
    assert b[:4] == b"GGUF"; pos = 4
    take("<I"); take("<Q"); kv = take("<Q")
    vals, arch, nvocab = {}, None, 0
    for _ in range(kv):
        key = string(); t = take("<I")
        wanted = any(key.endswith("." + w) for w in WANTED)
        if t == 8:
            v = string()
            if key == "general.architecture": arch = v
        elif t == 9:
            et = take("<I"); n = take("<Q")
            if et == 8:
                for _ in range(n): string()
            else:
                items = [take(SCALAR[et]) for _ in range(n)] if (wanted and n <= 4096) else [pos := pos + n * struct.calcsize(SCALAR[et])] and []
                if wanted: vals[key] = [float(x) for x in items]
            if key == "tokenizer.ggml.tokens": nvocab = n
        else:
            v = take(SCALAR[t])
            if wanted: vals[key] = [float(v)]
    g = lambda s: vals.get(f"{arch}.{s}")
    n_layer, n_embd = int(g("block_count")[0]), int(g("embedding_length")[0])
    heads = g("attention.head_count") or [1.0]
    kv_arr = g("attention.head_count_kv") or heads
    attn, kv_heads = n_layer, int(max(kv_arr))
    if len(kv_arr) > 1: attn = len([x for x in kv_arr if x > 0])
    elif g("full_attention_interval") and int(g("full_attention_interval")[0]) > 0: attn = n_layer // int(g("full_attention_interval")[0])
    kv_heads = max(1, kv_heads)
    key_len = int(g("attention.key_length")[0]) if g("attention.key_length") else n_embd // max(1, int(max(heads)))
    val_len = int(g("attention.value_length")[0]) if g("attention.value_length") else key_len
    rec_layers, rec = n_layer - attn, 0
    if rec_layers > 0:
        if g("ssm.inner_size") and g("ssm.state_size"):
            inner, st = g("ssm.inner_size")[0], g("ssm.state_size")[0]
            conv = g("ssm.conv_kernel")[0] if g("ssm.conv_kernel") else 4.0
            groups = g("ssm.group_count")[0] if g("ssm.group_count") else 1.0
            rec = int(4 * (st * inner + (conv - 1) * (inner + 2 * groups * st))) * rec_layers
        elif g("shortconv.l_cache"):
            rec = int(4 * (g("shortconv.l_cache")[0] - 1)) * n_embd * rec_layers
    return {"arch": arch, "nLayer": n_layer, "nEmbd": n_embd, "attnLayers": max(0, attn), "kvHeads": kv_heads,
            "keyLength": max(1, key_len), "valueLength": max(1, val_len), "nVocab": nvocab, "recurrentBytes": rec,
            "contextLength": int(g("context_length")[0]) if g("context_length") else None}

# phys_footprint growth around the whole load (n_ctx 2048, default n_ubatch, f16 KV; settled before/after, weights are
# mmap'd and excluded), measured on the iPhone 13 Pro Max by the harness `est_probe` / `[mem] est= actual=` (D05).
# Quant does not change it (same geometry, same graph). Entries without a measurement use the formula alone.
MEASURED_LOAD_MB = {
    "Qwen_Qwen3.5-2B-Q4_K_S.gguf": 97.0, "Qwen_Qwen3.5-2B-Q4_K_M.gguf": 97.0,
    "Llama-3.2-1B-Instruct-Q4_K_M.gguf": 136.0,
}

# V01: vision projector (mmproj GGUF) per repo, picked PocketPal's way (the f16 projector is the closest higher-quality
# match for Q4 models). Size and sha256 come from the HF tree, like the models'. Entries of a repo not listed are text-only.
MMPROJ = {"bartowski/Qwen_Qwen3.5-2B-GGUF": "mmproj-Qwen_Qwen3.5-2B-f16.gguf"}
MMPROJ_RE = re.compile(r"[-_.]*mmproj[-_.].+\.gguf$", re.I)  # PocketPal MMProjRegex (HFParse.isMMProj)

def projector(repo, trees):
    fn = MMPROJ.get(repo)
    if not fn: return None
    assert MMPROJ_RE.search(fn), fn
    f = trees[repo].get(fn)
    if not f or "lfs" not in f: sys.exit(f"missing LFS projector {repo}/{fn}")
    return {"hfRepo": repo, "hfFilename": fn, "sizeBytes": f["lfs"]["size"], "sha256": f["lfs"]["oid"]}

def build():
    trees, entries = {}, []
    for (model, name, quant, repo, fn, params, minram, thinking, tmpl, smp, tight, tags) in SPEC:
        t = trees.setdefault(repo, tree(repo))
        f = t.get(fn)
        if not f or "lfs" not in f: sys.exit(f"missing LFS file {repo}/{fn}")
        entries.append({"model": model, "displayName": name, "quant": quant, "hfRepo": repo, "hfFilename": fn,
                        "params": params, "sizeBytes": f["lfs"]["size"], "sha256": f["lfs"]["oid"], "minRamGB": minram,
                        "thinking": thinking, "chatTemplateHint": tmpl, "recommendedSampling": smp, "tags": tags,
                        "geometry": geometry(repo, fn),
                        **({"measuredLoadMB": MEASURED_LOAD_MB[fn]} if fn in MEASURED_LOAD_MB else {}),
                        **({"mmproj": projector(repo, trees)} if repo in MMPROJ else {})})
    return {"version": 1, "defaultID": "bartowski/Qwen_Qwen3.5-2B-GGUF/Qwen_Qwen3.5-2B-Q4_K_S.gguf", "entries": entries}

if __name__ == "__main__":
    doc = json.dumps(build(), indent=2) + "\n"
    if "--check" in sys.argv: sys.exit(0 if OUT.read_text() == doc else 1)
    OUT.write_text(doc); print(f"wrote {OUT} ({len(SPEC)} entries)")
