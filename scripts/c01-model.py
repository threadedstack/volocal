#!/usr/bin/env python3
"""Resolves a C01 key against Volocal/Resources/model-catalog.json and says how the model's work is split into invocations.

  scripts/c01-model.py <key>          prints: <catalog file name> <default|other> <vision|text> <full|probe|turns|override>
  scripts/c01-model.py --list         prints every key, one per line
  scripts/c01-model.py --times        prints every key with its estimated minutes

A key is `<model>-<quant>` in lower case (qwen3.5-2b-q4_k_s, ...); the catalog file name is accepted too.
Parts: `full` = the turns at the automatic size and the probe in one invocation; `probe` = mechanism and engine baselines only;
`<key>+turns` = the turns at the automatic size only; `<default key>+override` = the default model's turns at the user-override size.
A model whose single invocation would take more than LIMIT_MIN minutes at the pessimistic read speed READ_TPS is split into `<key>`
(probe) and `<key>+turns`. The estimate is the step arithmetic of validation/c01.sh's header, with n from the catalog geometry and the
fit of ContextSizing (approximate: weights, KV bytes per token, the 280 MB of other models, 73 MB of buffers, the 653 MB projector,
and the 1,391 MB headroom against the 4,096 MB limit)."""
import json, os, sys

READ_TPS = 280.0      # pessimistic read speed (tokens/s) for every model; the default model measures 327 to 417
LIMIT_MIN = 8.0       # one invocation stays under this, so it is under the 10-minute cap with room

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


def minutes(e, is_default):
    n = window(e)
    read = n / READ_TPS / 60                         # one read of the whole window
    reuse = 3 if is_default else 2
    setup = 0.5 + 0.25 + 0.3                         # build and identity check, select, recordings
    turns = setup + read + reuse * 0.3
    probe = (setup + 0.1 + (1.1 if e.get("mmproj") else 0.6) + 0.2     # weights, mechanism at 2,048 cells, small checkpoints
             + 0.8 * read + 0.1 + 2 * 0.18 * read + 0.3 + 0.4)           # fill to the trigger, copies, two builds, trials
    return {"turns": turns, "probe": probe, "full": turns + probe - setup}


def parts():
    out = {}
    for k, e in keys.items():
        m = minutes(e, k == default_key)
        if m["full"] > LIMIT_MIN:
            out[k] = ("probe", m["probe"]); out[k + "+turns"] = ("turns", m["turns"])
        else:
            out[k] = ("full", m["full"])
    out[default_key + "+override"] = ("override", 0.5 + 0.25 + 0.3 + 0.2 + 0.9)
    return out


if len(sys.argv) < 2 or sys.argv[1] == "--list":
    print("\n".join(parts())); sys.exit(0)
if sys.argv[1] == "--times":
    for k, (p, t) in parts().items(): print(f"{k:34s} {p:9s} {t:4.1f} min")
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
