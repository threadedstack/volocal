"""Stage `check`: the mix of the files, counted from the files themselves."""
import collections, json, os, re, sys


def load(p):
    return [json.loads(l) for l in open(p)]


def run(outdir):
    outdir = os.path.abspath(outdir)
    meta = {m["id"]: m for m in load(os.path.join(outdir, "reports-meta.jsonl"))}
    for name in ("reports.jsonl", "heldout-reports.jsonl"):
        rows = load(os.path.join(outdir, name))
        lab = collections.Counter("quiet" if r["answer"] == "[quiet]" else "speak" for r in rows)
        print("\n== %s: %d examples %s, quiet share %.2f" % (name, len(rows), dict(lab), lab["quiet"] / max(1, len(rows))))
        by = collections.Counter((("quiet" if r["answer"] == "[quiet]" else "speak"), meta[r["id"]]["reason"]) for r in rows)
        for (l, why), n in sorted(by.items()):
            print("  %-6s %-34s %d" % (l, why, n))
        pairs = collections.defaultdict(list)
        for r in rows:
            if meta[r["id"]]["pair"]:
                pairs[meta[r["id"]]["pair"]].append("quiet" if r["answer"] == "[quiet]" else "speak")
        full = [p for p, v in pairs.items() if sorted(v) == ["quiet", "speak"]]
        print("  pairs with both sides: %d (%d examples, %.0f%% of the file); users: %d" % (len(full), 2 * len(full), 100 * 2 * len(full) / max(1, len(rows)), len({meta[r["id"]]["user"] for r in rows})))
        print("  with tool round: %d, with follow-up: %d, with rules: %d, with history: %d, with a kept spoken report: %d, no memory: %d" % (
            sum(1 for r in rows if r.get("calls")), sum(1 for r in rows if r.get("after")), sum(1 for r in rows if r["rules"]), sum(1 for r in rows if r["history"]),
            sum(1 for r in rows if meta[r["id"]]["kept_report"]), sum(1 for r in rows if not r["memory"])))
        speak = [r for r in rows if r["answer"] != "[quiet]"]
        print("  tool rounds / speak: %.3f; follow-ups / speak: %.3f; moods used: %d" % (sum(1 for r in speak if r.get("calls")) / max(1, len(speak)), sum(1 for r in speak if r.get("after")) / max(1, len(speak)),
              len({re.match(r"\[mood:([a-z]+)", r["answer"]).group(1) for r in speak})))
    for name in ("reflections.jsonl", "heldout-reflections.jsonl"):
        rows = load(os.path.join(outdir, name))
        print("\n== %s: %d examples; empty lists: %d; intentions: %d; facts: %d" % (name, len(rows), sum(1 for r in rows if not r["output"]["intentions"] and not r["output"]["facts"] and not r["output"]["questions_i_am_curious_about"]),
              sum(len(r["output"]["intentions"]) for r in rows), sum(len(r["output"]["facts"]) for r in rows)))
        sizes = sorted(len(r["input"]) // 4 for r in rows)
        print("  input size (about tokens): min %d, median %d, max %d" % (sizes[0], sizes[len(sizes) // 2], sizes[-1]))


def readme(outdir):
    """README.md for the release: the renderer commit, the counts per label and reason, how the files were made."""
    import subprocess
    outdir = os.path.abspath(outdir)
    root = os.path.abspath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", ".."))
    git = lambda *a: subprocess.run(["git", "-C", root, *a], capture_output=True, text=True).stdout.strip()
    renderer = git("log", "-1", "--format=%H", "--", "Volocal/Perception/PerceptionPrompt.swift")
    meta = {m["id"]: m for m in load(os.path.join(outdir, "reports-meta.jsonl"))}
    lines = ["# perception-examples-v1", "",
             "Always-on training examples for the situation-report job: the model gets a situation report as the user message and answers `[quiet]` or one spoken line with its mood tag first.", "",
             "Renderer: every `report`, every `memory` block and every reflection `input` was written by the app's own `SituationReport`, `MemoryBlock` and `ReflectionPrompt` "
             "(`Volocal/Perception/PerceptionPrompt.swift` at commit `%s`), through `VolocalTests/PerceptionDatasetRenderTests.swift`; the generator is `scripts/perception-dataset/`." % renderer, "",
             "Text written by Qwen3.5-9B Q4_K_M on the Mac (people's lines, glances, memory notes, earlier chat, every spoken answer, every reflection output); scenes, labels and the report structure are planned by the generator.", ""]
    for name, title in (("reports.jsonl", "reports.jsonl"), ("heldout-reports.jsonl", "heldout-reports.jsonl (never train on it)")):
        rows = load(os.path.join(outdir, name))
        by = collections.Counter((("quiet" if r["answer"] == "[quiet]" else "speak"), meta[r["id"]]["reason"]) for r in rows)
        lab = collections.Counter(l for l, _ in by.elements())
        lines += ["## " + title, "", "%d examples: %d quiet, %d speak." % (len(rows), lab["quiet"], lab["speak"]), "", "| label | reason | count |", "|---|---|---|"]
        lines += ["| %s | %s | %d |" % (l, why, n) for (l, why), n in sorted(by.items())]
        lines.append("")
    for name in ("reflections.jsonl", "heldout-reflections.jsonl"):
        lines.append("`%s`: %d examples." % (name, len(load(os.path.join(outdir, name)))))
    rm = load(os.path.join(outdir, "reports-meta.jsonl")); fm = load(os.path.join(outdir, "reflections-meta.jsonl"))
    speak = [m for m in rm if m["label"] == "speak"]
    moods = collections.Counter(re.match(r"\[mood:([a-z]+)", r["answer"]).group(1) for r in load(os.path.join(outdir, "reports.jsonl")) if r["answer"] != "[quiet]")
    weak = collections.Counter(m["reason"] for m in speak if m.get("attempt", 0) >= 5)
    thin = sorted(collections.Counter((m["label"], m["reason"]) for m in rm).items(), key=lambda kv: kv[1])[:6]
    lines += ["", "## Least trusted", "",
              "Labels come from the scene plan only, never from the 9B. What to check first:", "",
              "- Spoken answers that needed 5 or more drafts before they passed the validators: %d of %d speak examples%s." % (sum(weak.values()), len(speak), (" (" + ", ".join("%s %d" % kv for kv in weak.most_common()) + ")") if weak else ""),
              "- Thinnest reasons: " + ", ".join("%s/%s %d" % (l, r, n) for (l, r), n in thin) + ".",
              "- Reflection outputs not accepted at the first temperature-0 draft (resampled): %d of %d; outputs where rules removed invalid facts, questions or intentions or wrote a relative day as a date: %d." % (sum(1 for m in fm if m["attempt"] > 0), len(fm), sum(1 for m in fm if m.get("edited"))),
              "- Moods: %d of the 33 appear in the spoken answers; attentive and curious are %d%% of them (the 9B leans on them)." % (len(moods), round(100 * (moods["attentive"] + moods["curious"]) / max(1, sum(moods.values())))),
              "- Reflections: %d of the 319 planned were kept (the rest never produced the reminder or fact the scene needs); the reminder-in-a-long-input cases are the thinnest." % len(fm),
              "- Reflection `empty` cases are set to empty lists by rule when the draft was not empty; `keep` and `complete` cases have the agenda applied by rule (kept items verbatim, finished items removed).",
              "- The people's lines, glances and notes are 9B text from per-user banks, so the same line can recur across a user's scenes; a cold-model 9B voice, not human writing.", ""]
    lines += ["", "`reports-meta.jsonl` lists, for each report id, its label, reason, pair id and user (for review only).", ""]
    open(os.path.join(outdir, "README.md"), "w").write("\n".join(lines))
    print("README.md written; renderer commit", renderer)
