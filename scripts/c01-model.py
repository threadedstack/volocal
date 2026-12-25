#!/usr/bin/env python3
"""Resolves a C01 key against Volocal/Resources/model-catalog.json and says how the model's work is split into invocations.

  scripts/c01-model.py <key>          prints: <catalog file name> <default|other> <vision|text> <full|probe|turns|override>
  scripts/c01-model.py --list         prints every key, one per line
  scripts/c01-model.py --times        prints every key with its estimated minutes

A key is `<model>-<quant>` in lower case (qwen3.5-2b-q4_k_s, ...); the catalog file name is accepted too.
Parts: mech (mechanism at a small size), single and uni (engine baselines at the automatic size on one sequence and on the unified buffer; `full` = both), turns (the app's own turns), override.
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


EVIDENCE = os.path.join(ROOT, "docs", "ai", "evidence", "C01")
# The default model's measured depth factor: a window fill (147 tok/s) against its small-context read speed in the mech part (about 276 tok/s).
DEPTH_FACTOR = 147.0 / 276.0


def measured_shallow(key):
    """The model's own read speed measured in its mech part (tokens/s at the small size), if that part has run."""
    try:
        d = json.load(open(os.path.join(EVIDENCE, f"{key}-mechanism.json")))
        return float(d.get("result", d)["secondContext"]["readTokensPerSecond"])
    except Exception:
        return None


def seconds(e, is_default, key=None):
    n = window(e)
    shallow = measured_shallow(key) if key else None
    # With a measured mech-part speed the model's speeds come from it (scaled by the default model's measured ratios); otherwise from the
    # default model's speeds scaled by parameter count (an estimate, replaced as soon as the model's mech part has run).
    scale = (shallow * DEPTH_FACTOR / FILL_TPS) if shallow else 1.88e9 / e["params"]
    vf, vc, vu = FILL_TPS * scale, CTX_BUILD * scale, UNI_BUILD * scale
    depth, build = 0.78 * n, 0.165 * n               # the trigger depth and build size measured at the default model's n
    reuse = 2
    read_turn = (n - 900) / (TURN_TPS * scale)
    out = {
        "mech": 5 + (130 if e.get("mmproj") else 90),                                          # weights, mechanism at 2,048 cells (+ image)
        "single": 5 + 10 + depth / vf + 10 + build / vc + 15,                                  # small ckpts, fill, ckpt copies, second-context build, select
        "uni": 5 + depth / vf + build / vu + 45 + 15,                                          # fill again, unified build, trials, select
        "turns": 10 + 15 + read_turn + reuse * 25,                                              # seed, select, the window read, reuse turns
        # A window read that does not fit one invocation is split in halves over two (the app stays loaded between them).
        "turnsa": 10 + 15 + 10 + read_turn / 2,                                                 # seed, select, warm-up, half the read
        "turnsb": 10 + read_turn / 2 + reuse * 25,                                              # verify, the other half, reuse turns
    }
    return out


ORDER = ["mech", "single", "uni", "turns"]


def partitions(items):
    """Every split of `items` into contiguous groups, fewest groups first."""
    n = len(items)
    out = []
    for mask in range(1 << (n - 1)):
        groups, cur = [], [items[0]]
        for i in range(1, n):
            if mask >> (i - 1) & 1: groups.append(cur); cur = []
            cur.append(items[i])
        groups.append(cur)
        out.append(groups)
    return sorted(out, key=len)


def name(g):
    return "+".join(g).replace("single+uni", "full")


def groups(e, is_default, key=None):
    """Contiguous groups of the parts, fewest groups first, each within LIMIT_S (setup counted once per group). `single` and `uni` stay
    together as `full` unless `full` alone does not fit. A part that does not fit alone is returned as its own group and flagged by
    --times (OVER): it needs a faster measured speed or a smaller cell."""
    s = seconds(e, is_default)
    n = window(e); shallow = measured_shallow(key) if key else None
    scale = (shallow * DEPTH_FACTOR / FILL_TPS) if shallow else 1.88e9 / e["params"]
    # Together, the unified context is restored from the single context's state: no second fill.
    s["full"] = s["single"] + 0.165 * n / (UNI_BUILD * scale) + 45
    # `turns` as one part when it fits an invocation alone, otherwise `turnsa` then `turnsb`, each its own invocation and consecutive.
    turn_parts = ["turns"] if SETUP + s["turns"] <= LIMIT_S else ["turnsa", "turnsb"]
    for order in (["mech", "full"], ["mech", "single", "uni"]):
        for opt in partitions(order):
            head = [(g, SETUP + sum(s[p] for p in g)) for g in opt]
            if all(c <= LIMIT_S for _, c in head):
                tail = [([p], SETUP + s[p]) for p in turn_parts]
                # `turns` may share an invocation with the engine part when both fit together.
                if turn_parts == ["turns"] and head and SETUP + sum(s[p] for p in head[-1][0]) + s["turns"] <= LIMIT_S:
                    return head[:-1] + [(head[-1][0] + ["turns"], SETUP + sum(s[p] for p in head[-1][0]) + s["turns"])]
                return head + tail
    return [([p], SETUP + s[p]) for p in ["mech", "single", "uni"] + turn_parts]


def parts():
    out = {}
    for k, e in keys.items():
        for i, (g, c) in enumerate(groups(e, k == default_key, k)):
            out[k if i == 0 else k + "+" + name(g)] = (name(g), c)
    out[default_key + "+override"] = ("override", SETUP + 10 + 3 * 25 + 4096 / FILL_TPS)
    return out


if len(sys.argv) < 2 or sys.argv[1] == "--list":
    print("\n".join(parts())); sys.exit(0)
if sys.argv[1] == "--times":
    for k, (p, t) in parts().items(): print(f"{k:34s} {p:16s} {t:4.0f} s{'  OVER the limit: needs a measured speed' if t > LIMIT_S else ''}")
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
