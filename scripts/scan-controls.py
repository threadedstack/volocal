#!/usr/bin/env python3
"""Control scanner for the harness UI registry (H01 / G1 #1).

Parses app Swift source (comments/strings masked, parentheses and braces matched) and, for every
interactive SwiftUI control construct, walks the whole modifier chain of that expression and
requires a `.harnessControl(id: ...)` declaration on it. Also fails on orphan `.harnessControl`
declarations (not attached to a control), duplicate ids, and ids that are not string literals.

  scan-controls.py            # scan, print summary, exit 1 on violations
  scan-controls.py --write    # also (re)write VolocalTests/Resources/control-manifest.json

The manifest is consumed by VolocalTests/UIRegistryCompletenessTests, which renders the views on
the iPhone and compares the real UIActionRegistry contents against it.
"""
import json, os, re, sys

ROOT = os.path.abspath(os.environ.get("SCAN_ROOT") or os.path.join(os.path.dirname(__file__), ".."))
SRC = os.path.join(ROOT, "Volocal")
EXCLUDE = {os.path.join(SRC, "Debug")}
MANIFEST = os.path.join(ROOT, "VolocalTests", "Resources", "control-manifest.json")

CONTROLS = ["Button", "TextField", "SecureField", "Toggle", "Slider", "Stepper", "Picker", "Menu",
            "NavigationLink", "TextEditor", "DatePicker", "ColorPicker", "Link", "EditButton",
            "PhotosPicker", "ShareLink", "ControlGroup", "TabView"]
CTRL_RE = re.compile(r"(?<![A-Za-z0-9_.])(" + "|".join(CONTROLS) + r")\s*[({]")
GESTURE_RE = re.compile(r"\.(onTapGesture|onLongPressGesture|gesture|simultaneousGesture|highPriorityGesture)\b")


def mask(text):
    """Blank comments and string contents (same length) so structure scanning is safe."""
    out = list(text); i = 0; n = len(text)
    while i < n:
        c = text[i]
        if text.startswith("//", i):
            while i < n and text[i] != "\n": out[i] = " "; i += 1
        elif text.startswith("/*", i):
            depth = 0
            while i < n:
                if text.startswith("/*", i): depth += 1; out[i] = out[i + 1] = " "; i += 2
                elif text.startswith("*/", i):
                    depth -= 1; out[i] = out[i + 1] = " "; i += 2
                    if depth == 0: break
                else:
                    if text[i] != "\n": out[i] = " "
                    i += 1
        elif c == '"':
            triple = text.startswith('"""', i)
            q = '"""' if triple else '"'
            i += len(q); depth = 0
            while i < n:
                if text.startswith("\\(", i): depth += 1; out[i] = out[i + 1] = " "; i += 2; continue
                if depth > 0:
                    if text[i] == "(": depth += 1
                    elif text[i] == ")": depth -= 1
                    if text[i] != "\n": out[i] = " "
                    i += 1; continue
                if text[i] == "\\": out[i] = " "; out[i + 1] = " " if text[i + 1] != "\n" else "\n"; i += 2; continue
                if text.startswith(q, i): i += len(q); break
                if text[i] != "\n": out[i] = " "
                i += 1
        else:
            i += 1
    return "".join(out)


def match(m, i, o, c):
    """m[i] == o; return index after the matching c."""
    depth = 0
    while i < len(m):
        if m[i] == o: depth += 1
        elif m[i] == c:
            depth -= 1
            if depth == 0: return i + 1
        i += 1
    raise SystemExit("unbalanced " + o)


def skip_ws(m, i):
    while i < len(m) and m[i] in " \t\r\n": i += 1
    return i


def chain_end(m, i):
    """i = index just after the constructor name. Return end index of the full expression chain."""
    if i < len(m) and m[i] == "(": i = match(m, i, "(", ")")
    return chain_tail(m, i)


def chain_tail(m, i):
    while True:
        j = skip_ws(m, i)
        if j < len(m) and m[j] == "{":                      # trailing closure
            i = match(m, j, "{", "}"); continue
        lab = re.compile(r"[A-Za-z_]\w*\s*:\s*\{").match(m, j)  # `} label: {`
        if lab and i > 0 and m[i - 1] == "}":
            i = match(m, lab.end() - 1, "{", "}"); continue
        mm = re.compile(r"\.[A-Za-z_]\w*").match(m, j)         # `.modifier`
        if mm:
            i = mm.end()
            k = i
            if k < len(m) and m[k] == "(": i = match(m, k, "(", ")")
            continue
        return i


def line_of(text, idx):
    return text.count("\n", 0, idx) + 1


def scan():
    violations, controls, seen_decl = [], [], {}
    for dp, dn, fn in os.walk(SRC):
        dn[:] = [d for d in dn if os.path.join(dp, d) not in EXCLUDE]
        for f in sorted(fn):
            if not f.endswith(".swift"): continue
            path = os.path.join(dp, f); rel = os.path.relpath(path, ROOT)
            text = open(path, encoding="utf-8").read(); m = mask(text)
            claimed = set()
            found = [(mm.start(), mm.end(1), mm.group(1)) for mm in CTRL_RE.finditer(m)]
            found += [(mm.start(), mm.end(), "." + mm.group(1)) for mm in GESTURE_RE.finditer(m)]
            for start, end, kind in sorted(found):
                if kind.startswith("."):
                    # gesture modifier: the control chain is whatever precedes; require the declaration
                    # on the chain that continues after it.
                    # the gesture call's own arguments (`.simultaneousGesture(DragGesture()...)`) and trailing closure
                    stop = chain_end(m, end)
                else:
                    stop = chain_end(m, end)
                seg = m[start:stop]
                decls = [d for d in re.finditer(r"\.harnessControl\s*\(", seg)]
                ln = line_of(text, start)
                if kind in ("TabView",) and not decls:
                    continue  # container, not itself actionable
                if not decls:
                    violations.append(f"{rel}:{ln}: {kind} has no .harnessControl(id:...) on its modifier chain")
                    continue
                for d in decls:
                    abs_idx = start + d.start()
                    if abs_idx in claimed:
                        continue
                    claimed.add(abs_idx)
                    arg_start = start + d.end()
                    arg_end = match(m, start + d.end() - 1, "(", ")")
                    orig = text[arg_start:arg_end - 1]
                    idm = re.match(r'\s*id:\s*"((?:[^"\\]|\\.)*)"', orig)
                    if not idm:
                        violations.append(f"{rel}:{ln}: harnessControl id is not a string literal"); continue
                    cid = idm.group(1)
                    if cid in seen_decl:
                        violations.append(f"{rel}:{ln}: duplicate id '{cid}' (also {seen_decl[cid]})")
                    seen_decl[cid] = f"{rel}:{ln}"
                    controls.append({"id": cid, "file": rel, "line": ln, "control": kind,
                                     "kind": "text" if re.search(r"text:\s*\$", orig) or re.search(r"\btext:", orig) else "action"})
            for d in re.finditer(r"\.harnessControl\s*\(", m):
                if d.start() not in claimed:
                    violations.append(f"{rel}:{line_of(text, d.start())}: orphan .harnessControl (not on a control's modifier chain)")
    controls.sort(key=lambda c: (c["file"], c["line"]))
    return controls, violations


def main():
    controls, violations = scan()
    for v in violations: print("LINT FAIL:", v)
    if violations:
        return 1
    if "--write" in sys.argv:
        os.makedirs(os.path.dirname(MANIFEST), exist_ok=True)
        new = json.dumps({"controls": [{k: v for k, v in c.items() if k != "line"} for c in controls]}, indent=2, sort_keys=True) + "\n"
        old = open(MANIFEST).read() if os.path.exists(MANIFEST) else ""
        if new != old:
            open(MANIFEST, "w").write(new); print("manifest updated:", os.path.relpath(MANIFEST, ROOT))
    print(f"scan-controls OK: {len(controls)} controls, all declared ({', '.join(c['id'] for c in controls)})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
