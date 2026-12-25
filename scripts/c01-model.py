#!/usr/bin/env python3
"""Resolves a C01 model key against Volocal/Resources/model-catalog.json.

  scripts/c01-model.py <key>          prints: <catalog file name> <default|other> <vision|text>
  scripts/c01-model.py --list         prints every key, one per line

A key is `<model>-<quant>` in lower case (qwen3.5-2b-q4_k_s, gemma-3-1b-q4_k_m, ...); the catalog file name is accepted too."""
import json, os, sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
cat = json.load(open(os.path.join(ROOT, "Volocal", "Resources", "model-catalog.json")))
default_file = cat["defaultID"].split("/")[-1]
keys = {f'{e["model"]}-{e["quant"]}'.lower(): e["hfFilename"] for e in cat["entries"]}
if len(sys.argv) < 2 or sys.argv[1] == "--list":
    print("\n".join(keys)); sys.exit(0)
k = sys.argv[1]
file = keys.get(k.lower()) or (k if k in keys.values() else None)
if not file:
    sys.stderr.write("unknown model key '%s'; keys: %s\n" % (k, ", ".join(keys))); sys.exit(2)
entry = next(e for e in cat["entries"] if e["hfFilename"] == file)
print(file, "default" if file == default_file else "other", "vision" if entry.get("mmproj") else "text")
