# The passage rule of the plan (section 5): whole sentences only.
#  - sentences are added until the passage has at least 20 words;
#  - a sentence that would take the passage past 55 words starts the next one;
#  - a single sentence over 55 words is a passage of its own;
#  - a passage left under 20 words (the next sentence would take it past 55, or the text ends) joins the passage before it
#    when the two together stay at or under 55 words, and otherwise stays as it is.
import re
ABBR = {"mr","mrs","ms","dr","st","vs","no","jr","sr","prof","gen","col","lt","sgt","capt","rev","hon","fig","inc","ltd","co","corp","mt","ft","etc","approx","ca","c","cf","e.g","i.e","u.s","u.k","b","d","r","vol","ed","eds","pp","p","al","dept","est","govt","jan","feb","mar","apr","jun","jul","aug","sep","sept","oct","nov","dec","sen","rep","gov","pres","cmdr","adm","maj","bros","ph.d","a.d","b.c","u.s.a"}
SPLIT = re.compile(r"(?<=[.!?])[\"')\]”’]*\s+(?=[\"'(\[“‘]*[A-Z0-9])")
def sentences(par):
    out = []; start = 0
    for m in SPLIT.finditer(par):
        last = re.findall(r"(\S+)$", par[start:m.start()])
        w = (last[0] if last else "").lower().rstrip(".").lstrip("(\"'[“‘")
        if w in ABBR or re.fullmatch(r"[a-z]", w): continue
        out.append(par[start:m.end()].strip()); start = m.end()
    if par[start:].strip(): out.append(par[start:].strip())
    return out
def passages(text):
    out = []; cur = []
    def flush():
        nonlocal cur
        if not cur: return
        if len(cur) < 20 and out and len(out[-1]) + len(cur) <= 55: out[-1] = out[-1] + cur
        else: out.append(cur)
        cur = []
    for par in text.splitlines():
        for s in sentences(par.strip()):
            w = s.split()
            if not w: continue
            if cur and len(cur) + len(w) > 55: flush()
            cur = cur + w
            if len(cur) >= 20: flush()
    flush()
    return [" ".join(p) for p in out]
