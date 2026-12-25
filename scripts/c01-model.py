#!/usr/bin/env python3
"""Resolves a C01 key against Volocal/Resources/model-catalog.json and says how the model's work is split into invocations.

  scripts/c01-model.py <key>          prints: <catalog file name> <default|other> <vision|text> <full|probe|turns|override>
  scripts/c01-model.py --list         prints every key, one per line
  scripts/c01-model.py --times        prints every key with its estimated minutes

A key is `<model>-<quant>` in lower case (qwen3.5-2b-q4_k_s, ...); the catalog file name is accepted too.
Parts: mech (mechanism at a small size), full (engine baselines at the automatic size), turns (the app's own turns), override.
`<default key>+override` = the default model's turns at the user-override size.
The parts of a model (mech, full, turns) are grouped into the fewest invocations that each fit LIMIT_S; the first group is `<key>`, the
others `<key>+<parts>`. The estimate uses n from the catalog geometry and the fit of ContextSizing (approximate: weights, KV bytes per
token, the 280 MB of other models, 73 MB of buffers, the 653 MB projector and the 1,391 MB headroom against the 4,096 MB limit) and the
speeds measured on the phone."""
import json, os, sys

# Speeds measured on the phone (Perf build, qwen3.5-2b-q4_k_s, docs/ai/evidence/C01): filling the window to the trigger depth (28,518
# tokens) read at 147 tok/s on average (187 over the first 3,100, 133 deeper); a 6,090-token build read 79 tok/s in a second context and
# 108 tok/s on the side sequence of the full unified buffer. Other models scale by parameter count (gemma-3-1b measured 285 tok/s over a
# 32,000-token window read, as 147 x 1.88 / 1.0 predicts).
FILL_TPS = 147.0      # tokens/s at 1.88 B parameters, averaged over a window fill
TURN_TPS = 100.0      # the app's own turn reading the whole window (36,347 tokens in 360 s), same scale
CTX_BUILD = 79.0      # second-context build, same scale
UNI_BUILD = 108.0     # unified side build, same scale
LIMIT_S = 520         # one invocation stays under this: the 600 s cap with a minute of margin

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
cat = json.load(open(os.path.join(ROOT, "Volocal", "Resources", "model-catalog.json")))
default_file = cat["defaultID"].split("/")[-1]
keys = {f'{e["model"]}-{e["quant"]}'.lower(): e for e in cat["entries"]}
default_key = next(k for k, e in keys.items() if e["hfFilename"] == default_file)


def window(e):
    g = e["geometry"]
    w = e["sizeBytes"] / 1048576
    kv = g["attnLayers"] * g["kvHeads"] * (g["keyLength"] + g["valueLength"]) * 2 / 1048576
    room = 4096 - 1391 - 280 - w - 73 - (653 if e.get("mmproj") else 0) - g["recurrentBytes"] / 1048576
    return min(g["contextLength"], int(room / kv / 256) * 256) if room > 0 and kv > 0 else 0


SETUP = 80   # seconds every invocation pays: build and identity check, settings, recordings, the forced select and read-back at the end


def seconds(e, is_default):
    n = window(e)
    scale = 1.88e9 / e["params"]
    vf, vc, vu = FILL_TPS * scale, CTX_BUILD * scale, UNI_BUILD * scale
    depth, build = 0.78 * n, 0.165 * n               # the trigger depth and build size measured at the default model's n
    reuse = 2
    return {
        "mech": 5 + (130 if e.get("mmproj") else 90),                                          # weights, mechanism at 2,048 cells (+ image)
        "full": 5 + 10 + depth / vf + 10 + build / vc + build / vu + 45 + 15,                  # fill, ckpt copies, two builds, trials, select
        "turns": 10 + 15 + (n - 900) / (TURN_TPS * scale) + reuse * 25,                         # seed, select, the window read, reuse turns
    }


def groups(e, is_default):
    """Contiguous groups of the parts mech, full, turns, fewest groups first, each within LIMIT_S (setup counted once per group)."""
    s = seconds(e, is_default)
    order = ["mech", "full", "turns"]
    options = [[order], [order[:2], order[2:]], [order[:1], order[1:]], [[p] for p in order]]
    for opt in options:
        costs = [SETUP + sum(s[p] for p in g) for g in opt]
        if all(c <= LIMIT_S for c in costs):
            return [(g, c) for g, c in zip(opt, costs)]
    return [([p], SETUP + s[p]) for p in order]


def parts():
    out = {}
    for k, e in keys.items():
        for i, (g, c) in enumerate(groups(e, k == default_key)):
            out[k if i == 0 else k + "+" + "+".join(g)] = ("+".join(g), c)
    out[default_key + "+override"] = ("override", SETUP + 10 + 3 * 25 + 4096 / FILL_TPS)
    return out


if len(sys.argv) < 2 or sys.argv[1] == "--list":
    print("\n".join(parts())); sys.exit(0)
if sys.argv[1] == "--times":
    for k, (p, t) in parts().items(): print(f"{k:34s} {p:16s} {t:4.0f} s")
    sys.exit(0)
k = sys.argv[1].lower()
if k not in parts():
    base = k.split("+")[0]
    hit = next((kk for kk, e in keys.items() if e["hfFilename"].lower() == base), None)
    k = (hit + k[len(base):]) if hit else k
if k not in parts():
    sys.stderr.write("unknown model key '%s'; keys: %s\n" % (sys.argv[1], ", ".join(parts()))); sys.exit(2)
base = k.split("+")[0]
e = keys[base]
print(e["hfFilename"], "default" if e["hfFilename"] == default_file else "other", "vision" if e.get("mmproj") else "text", parts()[k][0])
