#!/usr/bin/env python3
"""Timing model of validation/c02*.sh from C01's measured rates (scripts/c01-model.py, scripts/c01-times.json), and the keys of their parts.

  scripts/c02-model.py --list [c02|c02-full]   one key per line: <model key>, <model key>+spoken (c02.sh); <model key>+fill, <model key>+step (c02-full.sh, consecutive)
  scripts/c02-model.py --times        every key with its estimate and the limit it must stay under (OVER when it does not)
  scripts/c02-model.py <check> <key>  prints the part name of that key ("main"|"spoken"|"fill"|"step")

A part is a whole invocation: its seconds are SETUP + what it does, at C01's measured speeds (read speed with the window full, the unified build speed,
the seconds of a spoken turn); the limit is c01-model.py's LIMIT_S, derived from the worst measured overrun and run-to-run spread. A window is never
shrunk to fit: a script that does not fit is split in parts that run one after the other on the app as the first left it."""
import os, sys

HERE = os.path.dirname(os.path.abspath(__file__))
src = open(os.path.join(HERE, "c01-model.py")).read()
exec(compile(src[:src.index("if len(sys.argv) < 2 or sys.argv[1] == \"--list\":")], "c01-model.py", "exec"), globals())

TURN_S = 25.0        # a spoken or injected turn, utterance to the end of the reply (c01-model.py: "a turn is about 25 s")
NCTX = 4096          # the user-override size of c02.sh
TURNS_MAIN = 10      # injected turns of c02.sh (t1..t10)
BUILDS_MAIN = 5      # builds of c02.sh
SPOKEN = 6           # spoken turns of c02.sh's spoken part (warm-up, three normal, one that interrupts a build; one extra recording copy)
COPY_S = 3.0         # copying one recording to the phone


def scale(e, key):
    shallow = measured_shallow(key) if key else None
    return (shallow * DEPTH_FACTOR / FILL_TPS) if shallow else 1.88e9 / e["params"]


def estimates(key):
    e = keys[key]; s = scale(e, key)
    v_fill = FILL_TPS * s          # reading with the window full, averaged over a fill (147 tok/s at 1.88 B; 120 tok/s measured full-window read)
    v_build = UNI_BUILD * s        # the side sequence of the unified buffer at depth
    v_small = 243.4 * s / 1.0      # the fast band C01 measured over the first tokens (scripts/c01-times.json bandRatios)
    n = window(e)
    seed = (NCTX * 0.5) / v_small                                            # the conversation of about half the window, read once
    main = SETUP + 15 + seed + TURNS_MAIN * TURN_S + BUILDS_MAIN * (0.4 * NCTX / v_build) + 20
    spoken = SETUP + 15 + seed + SPOKEN * TURN_S + 5 * COPY_S
    # c02-full.sh: the window filled to the trigger (0.78 n, as c01-model.py's depth) and read once by the prewarm; the build of 0.165 n; the spoken turns.
    depth, build = 0.78 * n, 0.165 * n
    fill = SETUP + 15 + 2 * TURN_S + depth / v_fill + 6 * COPY_S
    step = SETUP + 10 + TURN_S + 3 * TURN_S + build / v_build + 3 * TURN_S
    return {"": main, "+spoken": spoken, "+fill": fill, "+step": step}


def all_keys():
    out = {}
    for k in keys:
        if k.split("-q")[0] not in ("qwen3.5-2b", "qwen3-1.7b", "llama-3.2-1b"): continue
        if k not in ("qwen3.5-2b-q4_k_s", "qwen3-1.7b-q4_k_m", "llama-3.2-1b-q4_k_m"): continue
        for suffix, secs in estimates(k).items(): out[k + suffix] = secs
    return out


if len(sys.argv) < 2 or sys.argv[1] == "--list":
    which = sys.argv[2] if len(sys.argv) > 2 else None
    print("\n".join(k for k in all_keys() if which is None or (which == "c02") == (not k.endswith(("+fill", "+step"))))); sys.exit(0)
if sys.argv[1] == "--times":
    for k, t in all_keys().items():
        print(f"{k:34s} {t:4.0f} s{'  OVER the limit ' + str(LIMIT_S) + ' s' if t > LIMIT_S else ''}")
    sys.exit(0)
check, k = sys.argv[1], sys.argv[2]
suffix = "+" + k.split("+")[1] if "+" in k else ""
part = {"c02": {"": "main", "+spoken": "spoken"}, "c02-full": {"+fill": "fill", "+step": "step"}}[check].get(suffix)
if part is None: sys.exit("no such part '%s' for %s" % (suffix, check))
print(part)
