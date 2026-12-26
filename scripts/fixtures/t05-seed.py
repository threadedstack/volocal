#!/usr/bin/env python3
"""The five-week seed of validation/t05*.sh and the checks that read what the scheduled summaries did with it (context plan T05).

  t05-seed.py seed <c> [route]       -> a list of timeline_seed arguments (one call each): the five weeks, dated from the local midnight of today (route: local | remote)
  t05-seed.py more <route>           -> timeline_seed arguments: one more finished day with notes, for the fallback step of t05-remote.sh
  t05-seed.py verify <dir> <prefix> [more] -> checks the summaries against the seed: reads <dir>/<prefix>rollup.json, memory.json, memory-before.json,
                                     timeline-before.json and timeline-after.json (more: the extra day of `more` was added too)

The seed (days counted back from today, every row dated inside its own local calendar day, so nothing waits for a clock):
  - ten days, 35 to 26 days ago, three exchanges each, every exchange with its note; a name, a number and a plan are said in the first three days
    and their fact lines are seeded;
  - one further day, 15 days ago, of real size: so many exchanges, each with its note, that the notes and the raw turns are both over `c`, the
    capacity of the writing model, so the cut into consecutive parts runs on the phone;
  - one day, 6 days ago, in the period that is not over, with a fact only its note holds (no fact line): its day summary is the only summary of it;
  - one day, 5 days ago, with three exchanges and no notes: the real note job writes them, then the day job and the period jobs run.
Periods of two weeks from the first turn end 21 and 7 days ago, so both are finished. A fact only its note holds (no fact line) is also said 32 days ago,
inside the first period: only the period summary stands for it once the block shows that. All text is synthetic.
"""
import json, math, sys, time
sys.dont_write_bytecode = True
from datetime import datetime, timedelta

PLANTED = [
    (35, "My name is Dana and I live in Lisbon.", "Nice to meet you Dana, Lisbon is lovely.",
     "The user, Dana, said she lives in Lisbon.", ["I'm Dana", "I live in Lisbon"]),
    (34, "My locker number is 4417, please remember it.", "Locker 4417, I'll remember it.",
     "The user said her locker number is 4417.", ["my locker number is 4417"]),
    (33, "We are flying to Lisbon in March for our anniversary.", "Lisbon in March sounds wonderful.",
     "The user plans to fly to Lisbon in March for an anniversary.", ["we are flying to Lisbon in March for our anniversary"]),
]
# Said once each, with a note that holds the number and no fact line: what the lookup checks find only through a summary (validation/t05-lookup.sh).
PERIOD_FACT = ("My bicycle frame number is 5528, please keep it.", "I'll keep the frame number 5528.", "The user gave the frame number of their bicycle: 5528.", "5528", "What is my bicycle frame number?")
DAY_FACT = ("The ferry to Madeira leaves from gate 3961 at seven.", "Gate 3961 at seven, noted.", "The user said the ferry to Madeira leaves from gate 3961 at seven.", "3961", "Which gate does the Madeira ferry leave from?")
ACTIVITIES = ["walking in the park", "baking bread", "repairing a bicycle", "reading about volcanoes", "painting a fence", "learning the cello",
              "sorting old photographs", "growing tomatoes", "cooking a stew", "swimming at the lake", "building a bookshelf", "writing postcards",
              "folding laundry", "feeding the ducks", "tuning a guitar", "knitting a scarf", "planting herbs"]
# Every seeded exchange has its own detail: minutes (100 + k) and a name no other exchange has. The name is an invented word the embedding model's
# tokenizer splits into several pieces (no vocabulary word is built like these), so a question that names it passes the recall gate by its term-kind
# rule (4.10) and the full-text search finds the exchange's rows by it alone.
def person(k):
    onset = ["Zv", "Kr", "Qu", "Xy", "Vl", "Gj", "Pf", "Bj", "Dr", "Fn"]
    mid = ["or", "an", "el", "ix", "um", "ay", "eo", "ul"]
    coda = ["ykan", "thro", "ndrev", "voki", "skel", "lmar", "rzin", "ftoq", "wuld", "pyth", "gnar", "xoli", "jemb"]
    return onset[k % 10] + mid[(k // 10) % 8] + coda[(k // 80) % 13]

def midnight(days_ago):
    d = datetime.now().replace(hour=0, minute=0, second=0, microsecond=0) - timedelta(days=days_ago)
    return time.mktime(d.timetuple())

def detail(day, j):
    """(minutes, activity, friend) of the j-th exchange of a day: the detail its note and its question carry."""
    k = day * 7 + j
    return 100 + k, ACTIVITIES[k % len(ACTIVITIES)], person(k)

def exchange(day, j, filler_words=0):
    """(user, reply, note, facts) of the j-th exchange of a day; synthetic, with numbers the note repeats."""
    k = day * 7 + j
    act, friend, mins = ACTIVITIES[k % len(ACTIVITIES)], person(k), 100 + k
    pad = " ".join("detail%d" % (k * 100 + i) for i in range(filler_words))
    user = f"Today I spent {mins} minutes {act} with {friend}. {pad}".strip()
    reply = f"That sounds like a good use of {mins} minutes with {friend}. {pad}".strip()
    note = f"The user spent {mins} minutes {act} with {friend}; the assistant found it a good use of the time."
    return user, reply, note, []

def seed(c, route):
    turns, notes, facts = [], [], []
    def add(day, hour, j, user, reply, note, fl):
        ts = midnight(day) + hour * 3600 + j * 600
        a = len(turns)
        turns.append({"role": "user", "text": user, "ts": ts})
        turns.append({"role": "assistant", "text": reply, "ts": ts + 30, "route": route})
        if note is not None:
            notes.append({"from": a, "to": a + 1, "text": note})
            for f in fl: facts.append({"text": f, "turn": a})
    for i, day in enumerate(range(35, 25, -1)):
        for j in range(3):
            if j == 0 and i < len(PLANTED):
                _, user, reply, note, fl = PLANTED[i]
                add(day, 10, j, user, reply, note, fl)
            elif j == 0 and day == 32:
                add(day, 10, j, PERIOD_FACT[0], PERIOD_FACT[1], PERIOD_FACT[2], [])
            else:
                user, reply, note, fl = exchange(day, j)
                add(day, 10, j, user, reply, note, fl)
    # The day of real size: every note and every raw exchange has more than `w` words, so `n` of them are over `c` tokens (a token is never longer than
    # a word's worth of letters, so words are a lower bound of tokens): both the notes and the raw turns are over c.
    wnote = len(exchange(15, 0)[2].split())
    n = math.ceil((c + 1) / wnote) + 1
    for j in range(n):
        user, reply, note, fl = exchange(15, j, filler_words=wnote)
        ts = midnight(15) + 3600 + j * 5
        assert 3600 + j * 5 < 20 * 3600, "the day of real size must stay inside its own calendar day"
        a = len(turns)
        turns.append({"role": "user", "text": user, "ts": ts})
        turns.append({"role": "assistant", "text": reply, "ts": ts + 2, "route": route})
        notes.append({"from": a, "to": a + 1, "text": note})
    # A day of the period that is not over, with its notes; one of its notes holds a fact that has no fact line.
    for j in range(3):
        if j == 1: add(6, 10, j, DAY_FACT[0], DAY_FACT[1], DAY_FACT[2], [])
        else:
            user, reply, note, fl = exchange(6, j)
            add(6, 10, j, user, reply, note, fl)
    # The day without notes: the real note job writes them.
    for j in range(3):
        user, reply, _, _ = exchange(5, j)
        add(5, 10, j, user, reply, None, [])
    return {"turns": turns, "notes": notes, "facts": facts, "reset": True}

def batches(args, size=300):
    """The seed as several timeline_seed calls (a command line has a size limit): at most `size` rows each, cut between exchanges, note and fact
    row indices made relative to their batch; only the last one resets the chat."""
    turns, notes, facts, out = args["turns"], args["notes"], args["facts"], []
    for start in range(0, len(turns), size):
        end = min(len(turns), start + size)
        out.append({"turns": turns[start:end],
                    "notes": [dict(n, **{"from": n["from"] - start, "to": n["to"] - start}) for n in notes if start <= n["from"] < end],
                    "facts": [dict(f, turn=f["turn"] - start) for f in facts if start <= f["turn"] < end],
                    "reset": False})
    out[-1]["reset"] = True
    return out

def more(route):
    turns, notes = [], []
    for j in range(2):
        user, reply, note, _ = exchange(3, j)
        ts = midnight(3) + 10 * 3600 + j * 600
        a = len(turns)
        turns += [{"role": "user", "text": user, "ts": ts}, {"role": "assistant", "text": reply, "ts": ts + 30, "route": route}]
        notes.append({"from": a, "to": a + 1, "text": note})
    return {"turns": turns, "notes": notes, "reset": True}

def local_day(ts):
    return datetime.fromtimestamp(ts).date()

def verify(d, prefix, with_more):
    ld = lambda n: (lambda x: x.get("result", x))(json.load(open(f"{d}/{prefix}{n}.json")))
    roll, mem, before, after = ld("rollup"), ld("memory"), ld("timeline-before"), ld("timeline-after")
    ok = True
    def gate(name, cond, detail=""):
        nonlocal ok; ok &= bool(cond); print(("PASS " if cond else "FAIL ") + name + (" " + detail if detail else ""))
    sums = roll["summaries"]
    days = [s for s in sums if s["level"] == 2]; periods = [s for s in sums if s["level"] == 3]
    entries = mem["noteTokens"]
    notes = [e for e in entries if e["level"] == 1]
    gate("nothing is due any more", roll["nothingDue"], "(due: %s)" % roll["due"])
    # A day summary for every finished day: every note lies inside a day summary's span, and each seeded day has summaries starting inside it.
    # The notes of the day that has not finished (the run's own live turns, after the newest day summary) have none yet: nothing is due for them (the gate above).
    # Every note up to the newest day summary must lie under one.
    newest = max((s["last"] for s in days), default=0)
    # A day of real size is cut into parts of up to `c`; the note left alone after its last part is not summarised (4.3: "A span whose only input is a
    # single note is not summarised: that note stands for the span"): the one note right after the last part of that day, before any other summary.
    big_day = datetime.now().date() - timedelta(days=15)
    bigs = [s for s in days if local_day(s["start"]) == big_day]
    tail_end = max((s["last"] for s in bigs), default=None)
    def stands(n):
        if tail_end is None or n["first"] <= tail_end: return False
        later = [s["first"] for s in days if s["first"] > tail_end]
        return n["last"] < min(later, default=10 ** 12) and sum(1 for m in notes if tail_end < m["first"] < min(later, default=10 ** 12)) == 1
    uncovered = [n["id"] for n in notes if n["first"] <= newest and not any(s["first"] <= n["first"] and n["last"] <= s["last"] for s in days) and not stands(n)]
    gate("every note is under a day summary", not uncovered, "(%d notes, %d day summaries, %d notes of the unfinished day)" % (len(notes), len(days), sum(1 for n in notes if n["first"] > newest)))
    seeded_days = list(range(35, 25, -1)) + [15, 6, 5] + ([3] if with_more else [])
    missing = [x for x in seeded_days if not any(local_day(s["start"]) == (datetime.now().date() - timedelta(days=x)) for s in days)]
    gate("a day summary for every finished day", not missing, "(missing days ago: %s)" % missing)
    big = [s for s in days if local_day(s["start"]) == datetime.now().date() - timedelta(days=15)]
    gate("the day of real size was cut into consecutive parts", len(big) >= 2 and all(a["last"] < b["first"] for a, b in zip(sorted(big, key=lambda s: s["first"]), sorted(big, key=lambda s: s["first"])[1:])), "(%d parts)" % len(big))
    # Both finished two-week periods.
    first_ts = before["firstTs"]
    b0 = local_day(first_ts)
    p0 = [s for s in periods if b0 <= local_day(s["start"]) < b0 + timedelta(days=14)]
    p1 = [s for s in periods if b0 + timedelta(days=14) <= local_day(s["start"]) < b0 + timedelta(days=28)]
    gate("a period summary for each of the two finished periods", p0 and p1, "(%d and %d)" % (len(p0), len(p1)))
    # The notes of the two finished periods (the days that began before the third period) are all under a period summary; the later days are not yet.
    old = [n for n in notes if any(s["first"] <= n["first"] and n["last"] <= s["last"] for s in days if local_day(s["start"]) < b0 + timedelta(days=28))]
    gate("every note of the two finished periods is under a period summary", old and all(any(s["first"] <= n["first"] and n["last"] <= s["last"] for s in periods) for n in old), "(%d notes)" % len(old))
    # Shorter than its source, passing the checks, written from raw turns or notes only, never from a summary.
    jobs = [j for j in roll["jobs"] if j.get("accepted")]
    gate("every summary written is shorter than its source", jobs and all(j["summaryTokens"] < j["sourceTokens"] for j in jobs), "(%d jobs, rejections %s)" % (len(jobs), roll["rejections"]))
    gate("no summary is written from another summary", all(s["sourceLevel"] in (0, 1) for s in sums))
    gate("a job of each level ran", {j["level"] for j in jobs} >= {2, 3})
    gate("a summary cites its span", all(s["first"] <= s["last"] and s["start"] <= s["end"] for s in sums))
    # The raw turns and the notes are unchanged: nothing is deleted, every note that was there is still there.
    gate("the raw turn count is unchanged by the summaries", after["turns"] >= before["turns"], "(%d, then %d)" % (before["turns"], after["turns"]))
    ids = {e["id"] for e in json.load(open(f"{d}/{prefix}memory-before.json")).get("result", {}).get("noteTokens", []) if e["level"] == 1}
    gate("every note that was written is still there", ids <= {n["id"] for n in notes}, "(%d then %d)" % (len(ids), len(notes)))
    # The block shows each stretch once, at its highest level.
    for path in ("local", "remote"):
        blk = mem.get(path) or {}
        es = blk.get("entries") or []
        if not es: continue
        clash = [(a["id"], b["id"]) for i, a in enumerate(es) for b in es[i + 1:] if a["first"] <= b["last"] and b["first"] <= a["last"]]
        gate("the %s memory block shows each stretch once" % path, not clash)
        top = max(e["level"] for e in es)
        gate("the %s memory block holds the highest level there is (%d)" % (path, top), top >= 2, "(levels %s)" % sorted({e["level"] for e in es}))
    return 0 if ok else 1

def pick(kind, path):
    """The gate of a lookup: a detail of one seeded exchange that the summary covering it holds. The detail is the exchange's minutes (said by no other seeded
    note) next to its name (an invented word no other note has): the summary holds both, so the question that names the person is answered by the
    summary, and the name is what recall's term-kind rule finds the raw rows by. kind: day (the days the block shows by their day summary) or period
    (the days it shows by their period summary). Reads memory_state with `preview`; prints shell assignments, or exits 1 when no seeded detail is in
    the summary that covers it."""
    import re
    mem = json.load(open(path)); mem = mem.get("result", mem)
    entries = mem["preview"]["entries"]
    seeded = [n for n in mem["noteTexts"] if n.get("model") == "seed"]
    shape = re.compile(r"spent (\d+) minutes (.+?) with (\w+);")
    parsed = [(n, shape.search(n["text"])) for n in seeded]
    count = {}
    for n, m in parsed:
        for tok in set(re.findall(r"\w+", n["text"])): count[tok] = count.get(tok, 0) + 1
    level = 2 if kind == "day" else 3
    name = "DAY" if kind == "day" else "PER"
    cands = []
    for n, m in parsed:
        if not m or count[m.group(1)] != 1 or count[m.group(3)] != 1: continue
        cover = next((e for e in entries if e["level"] == level and e["first"] <= n["first"] and n["last"] <= e["last"]), None)
        if cover: cands.append((n, m, bool(re.search(r"\b%s\b" % m.group(1), cover["text"])) and bool(re.search(r"\b%s\b" % m.group(3), cover["text"]))))
    held = [c for c in cands if c[2]]
    if not held:
        print("no seeded detail (minutes and name) of the %s is in the %s summary that covers it" % (kind, kind), file=sys.stderr)
        return 1
    # (i) asks about a detail the summary holds. (ii) and (iii) ask about another exchange under the same kind of summary: the answer of (i) is saved as a
    # note and a fact line with its number, which the block would show again, so the cut block of (ii) and (iii) cannot be measured on the same detail.
    # Another detail the summary holds: without a second one the kind fails.
    first = held[0]
    second = next((c for c in held if c[0] is not first[0]), None)
    if second is None:
        print("no second seeded detail (minutes and name) of the %s is in the %s summary that covers it, for the cut lookups" % (kind, kind), file=sys.stderr)
        return 1
    def q(m): return "How many minutes did I spend with %s?" % m.group(3)
    print("%sFACT=%s" % (name, first[1].group(1)))
    print("Q_%s=\"%s\"" % (name, q(first[1])))
    print("%sCUT=%s" % (name, second[1].group(1)))
    print("Q_%sC=\"%s\"" % (name, q(second[1])))
    print("Q_%sC2=\"%s Look it up in your memory.\"" % (name, q(second[1])))
    print("%sCUTSEQ=%d" % (name, second[0]["first"]))
    return 0

if __name__ == "__main__":
    cmd = sys.argv[1]
    if cmd == "seed": print(json.dumps(batches(seed(int(sys.argv[2]), sys.argv[3] if len(sys.argv) > 3 else "local"))))
    elif cmd == "more": print(json.dumps(more(sys.argv[2] if len(sys.argv) > 2 else "local")))
    elif cmd == "verify": sys.exit(verify(sys.argv[2], sys.argv[3], len(sys.argv) > 4 and sys.argv[4] == "more"))
    elif cmd == "pick": sys.exit(pick(sys.argv[2], sys.argv[3]))
    else: sys.exit("seed | more | verify | pick")
