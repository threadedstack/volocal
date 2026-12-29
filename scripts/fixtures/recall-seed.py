#!/usr/bin/env python3
"""Data and checks of validation/t03.sh (automatic recall).
  seed                          -> timeline_seed arguments: the saved turns, some of them the facts asked for later
  probes                        -> recall_probe arguments: paraphrases, exact words, then unrelated utterances
  phone <probes.json> <out>     -> the phone's scores and decisions against docs/ai/evidence/T03/calibration.json (same embedder id)
  local <evidence dir>          -> checks the passes with the chat model on the phone
  timebound <evidence dir>      -> checks the block against the wait the user sets (time bound, plan item 11)
  remote <evidence dir>         -> checks the passes with the Mac server
"""
import json, pathlib, statistics, subprocess, sys
sys.dont_write_bytecode = True

PAIRS = [
    ("My sister Dana's wedding is on June 14.", "I'll remember that."),
    ("The garage door code is 4471.", "Noted."),
    ("I ran into my old neighbour Zbigniew at the market today and he gave me his new phone number, 555 0142.", "Nice to catch up with an old neighbour."),
    ("I can't stand cilantro, it tastes like soap to me.", "No cilantro for you, got it."),
    ("My dog is called Biscuit and he is a three year old beagle.", "Biscuit sounds adorable."),
    ("I started a new job at the hospital as a night nurse.", "Congratulations on the new job."),
    ("My dentist appointment is next Tuesday at nine.", "I hope it goes well."),
    ("We are flying to Lisbon in March for our anniversary.", "Lisbon is lovely in spring."),
    ("I'm training for a half marathon in October.", "That takes dedication."),
    ("My favourite band is Radiohead.", "Great taste."),
    ("My landlord is raising the rent by two hundred dollars.", "That's frustrating."),
    ("I'm allergic to penicillin.", "That's important to know."),
    ("My car is a blue Subaru Outback from 2015.", "A sturdy car."),
    ("Tell me something interesting about octopuses.", "They have three hearts."),
    ("What's a good way to fall asleep faster?", "Try keeping the room cool and dark."),
    ("I watched a documentary about volcanoes last night.", "Volcanoes are fascinating."),
    ("The weather has been so rainy this week.", "Rain can be cosy though."),
    ("I think I'll make pasta for dinner.", "Pasta is always a good choice."),
    ("How far away is the moon?", "About 384,000 kilometres."),
    ("I'm feeling pretty tired today.", "Rest when you can."),
    ("Do you like jazz?", "I enjoy the improvisation in it."),
]
# The questions of the turns in t03.sh and the word each reply has to hold.

PLAIN_TURNS = ["Tell me a joke.", "What's the capital of Australia?", "What is the speed of light?"]
# The questions of the turns in t03.sh (each is found by the committed gate on the committed set) and the word each reply has to hold.
ASK = [("What's my locker combination?", "27"), ("What do I call my beagle?", "biscuit"), ("When is Dana getting married?", "june")]
RELATED = [a for a, _ in ASK] + [
    "When is Dana getting married?", "What's the code for the garage?", "Which herb do I hate?", "What's my dog's name?", "Where do I work now?",
    "When do I see the dentist?", "Where are we going for our anniversary?", "What race am I training for?", "Which band do I love?",
    "How much is my rent going up?", "What medicine am I allergic to?", "What kind of car do I drive?", "Is my sister's wedding in the summer?",
    "Can you suggest a recipe without the herb I dislike?", "Should I take Biscuit for a walk?"]
# Exact names and numbers asked alone: the words are the only thing they share with the saved turn, so the text branch decides.
EXACT = [("What's Zbigniew's number?", "0142"), ("Zbigniew?", "0142"), ("4471", "4471"), ("Biscuit", "biscuit"), ("Radiohead?", "radiohead"),
         ("penicillin", "penicillin"), ("Lisbon", "lisbon"), ("Subaru Outback", "subaru"), ("cilantro", "cilantro"), ("code", "4471")]
# The first ten are the "ten unrelated turns" that must recall nothing; the rest are recorded with them.
UNRELATED = [
    "Tell me a joke.", "What's the capital of Australia?", "How do airplanes stay in the air?", "Can you count to ten?", "What should I read next?",
    "Explain how a rainbow forms.", "Sing me a song.", "What's two plus two?", "Why is the sky blue?", "What time zone is Tokyo in?",
    "I'm bored.", "Good morning!", "How many legs does a spider have?", "I love sunny days.", "Let's play a game.", "Do you ever get lonely?",
    "That's really funny.", "How do you make pancakes?", "What is a black hole?", "I had a long day at work."]

def committed_args():
    out = subprocess.run([sys.executable, str(pathlib.Path(__file__).resolve().parent / "recall-rules3.py"), "dump-args"], capture_output=True, text=True, check=True).stdout
    return json.loads(out)

def rows92():
    return committed_args()["rows"]

def saved():
    """Every saved turn, oldest first, as (role, text, daysAgo)."""
    out = []
    for i, (u, a) in enumerate(PAIRS):
        out += [("user", u, 20 - i * 0.5), ("assistant", a, 20 - i * 0.5)]
    return out

fails = 0
def check(ok, what):
    global fails
    print(("PASS " if ok else "FAIL ") + what)
    if not ok: fails += 1

def load(path):
    d = json.load(open(path))
    return d.get("result", d)

CALIBRATION = pathlib.Path(__file__).resolve().parents[2] / "docs/ai/evidence/T03/calibration.json"

FIXTURE = pathlib.Path(__file__).resolve().parents[2] / "VolocalTests/Resources/recall-calibration-vectors.json"

def fixture():
    return json.load(open(FIXTURE))

def phone(src, dst):
    """The phone's own recall decisions for every calibration query, against the committed set's (Mac vectors, the fitted cut)."""
    fx = fixture()
    reports = load(src)["reports"]
    queries = fx["queries"]
    check(len(reports) == len(queries) and [r["query"] for r in reports] == [q["text"] for q in queries], "the phone probed the calibration's queries")
    cal = json.load(open(CALIBRATION))
    check(all(r["embedder"] == cal["embedder"]["id"] for r in reports), f"the phone's search model is the one calibrated ({cal['embedder']['id']})")
    check(all(abs(r["cut"] - cal["cut"]) < 1e-9 for r in reports), f"the app holds the committed cut {cal['cut']:.4f}")
    rows, drift = [], []
    for pos, expected in zip(fx["positives"], fx["foundAtBase92"]):
        r = reports[pos["query"]]
        found = any(seq - 1 in pos["factRows"] for seq in r["rows"])
        rows.append({"query": r["query"], "kind": "positive", "expected": expected, "phone": found, "gap": r.get("gap"), "termRows": len(r["termRows"])})
        if found != expected: drift.append(r["query"])
    accepted = []
    for u in fx["unrelated"]:
        r = reports[u]
        rows.append({"query": r["query"], "kind": "unrelated", "expected": False, "phone": r["used"] > 0, "gap": r.get("gap")})
        if r["used"] > 0: accepted.append(r["query"])
    check(not accepted, f"no unrelated query is accepted on the phone ({len(fx['unrelated'])} asked) {accepted}")
    print(f"REPORT positives found on the phone {sum(x['phone'] for x in rows if x['kind'] == 'positive')} against the committed {sum(fx['foundAtBase92'])}; decisions that differ from the committed set: {drift}")
    zbig = next(r for r in reports if r["query"] == "Zbigniew?")
    check(zbig["termRows"] and "0142" in zbig["block"], "a name asked alone is recalled by the term-kind rule")
    for (q, fact) in ASK:
        r = next(r for r in reports if r["query"] == q)
        check(fact in r["block"].lower() or fact == "27" and "27 14 9" in r["block"], f"asked \"{q}\": the block holds the saved turn ({r['tokens']} tokens, ceiling {r['ceiling']})")
    ms = sorted(r["searchMs"] for r in reports)
    print(f"REPORT recall search on the phone at {reports[0]['rowsSearched']} rows: median {ms[len(ms) // 2]:.1f} ms, max {ms[-1]:.1f} ms per query")
    json.dump({"embedder": cal["embedder"]["id"], "cut": cal["cut"], "queries": rows, "differing": drift,
               "perQueryMsOnThePhone": {"rowsSearched": reports[0]["rowsSearched"], "median": ms[len(ms) // 2], "max": ms[-1]}}, open(dst, "w"), indent=1)

def drift(dump_path, dst):
    """How far the phone's embeddings are from the Mac's that the cut was fitted on: the cosine of each calibration row and query."""
    fx = fixture(); dump = load(dump_path)
    def cos(a, b): return sum(x * y for x, y in zip(a, b)) / ((sum(x * x for x in a) * sum(y * y for y in b)) ** 0.5)
    rc = [cos(dump["rows"][r["text"]], r["vector"]) for r in fx["rows"]]
    qc = [cos(dump["queries"][q["text"]], q["vector"]) for q in fx["queries"]]
    check(dump["embedder"] == fx["embedder"], "the phone's embedder id is the fixture's")
    out = {"rowsMinCosine": min(rc), "queriesMinCosine": min(qc), "rowsMeanCosine": sum(rc) / len(rc), "queriesMeanCosine": sum(qc) / len(qc)}
    print("REPORT phone against Mac vectors:", json.dumps(out))
    json.dump(out, open(dst, "w"), indent=1)

def turns(ev, name, kind):
    return [load(f"{ev}/{name}-{kind}-{i}.json") for i in range(3)]

def moods(ev, name, n):
    """The rows of one pass: everything after its Reset chat marker. `n` turns were asked (user + reply each); tool rows (knowledge_search) are not turns."""
    allrows = load(f"{ev}/{name}-rows.json")["rows"]
    marks = [i for i, r in enumerate(allrows) if r["role"] == "reset"]
    check(bool(marks), f"{name}: the pass's Reset chat marker is among the saved rows")
    rows = allrows[marks[-1] + 1:] if marks else allrows
    users = [r for r in rows if r["role"] == "user"]
    check(all("[Facts you remember" not in r["text"] and "[End of memory]" not in r["text"] for r in users) and len(users) == n, f"{name}: the saved user turns ({len(users)}) hold only the user's words")
    replies = [r for r in rows if r["role"] == "assistant"]
    check(len(replies) == n and all(r.get("mood") for r in replies), f"{name}: every reply ({len(replies)}) carries a mood ({[r.get('mood') for r in replies]})")

def local(ev):
    on_ask, on_plain = turns(ev, "02-on", "ask"), turns(ev, "02-on", "plain")
    off_ask, off_plain = turns(ev, "03-off", "ask"), turns(ev, "03-off", "plain")
    for (q, fact), t in zip(ASK, on_ask):
        rec = t["recall"]
        check(t["backend"] == "local" and fact in t["reply"].lower() and rec["used"] > 0 and rec["tokens"] <= rec["ceiling"],
              f"phone model, recall on, \"{q}\": the reply holds \"{fact}\" (block {rec.get('tokens')} tokens, ceiling {rec.get('ceiling')} of {rec.get('freeCells')} free cells)")
    for (q, fact), t in zip(ASK, off_ask):
        # Plan 4.11 (context-plan.md, "recall off, tool on"): the memory tool is always on; with recall off the model may call `search_memory` and use
        # the fact. So with recall off the fact reaches the reply ONLY through a `search_memory` call: no call, the reply does not hold it; a call, its
        # result holds it. Either way recall itself was skipped.
        called = "search_memory" in t.get("toolCalls", [])
        results = " ".join(r["text"] for r in t.get("toolResults", []) if r.get("name") == "search_memory").lower()
        if called:
            check(t["recall"].get("skipped") == "off" and fact in results, f"phone model, recall off, \"{q}\": the model called search_memory and its result holds \"{fact}\" (the fact came by the tool)")
        else:
            check(fact not in t["reply"].lower() and t["recall"].get("skipped") == "off", f"phone model, recall off, \"{q}\": no search_memory call, the reply does not hold \"{fact}\"")
    exact_on, exact_off = load(f"{ev}/02-exact-on.json"), load(f"{ev}/03-exact-off.json")
    check(exact_on["backend"] == "local" and "0142" in exact_on["recall"]["block"] and exact_on["recall"]["termRows"],
          "the name \"Zbigniew\" asked alone is recalled by the term-kind rule: the turn's block holds 0142")
    check(exact_off["recall"].get("skipped") == "off" and not exact_off["recall"].get("block"), "the same name with recall off: no block")
    for q, t in zip(PLAIN_TURNS, on_plain):
        check(t["recall"]["used"] == 0, f"phone model, unrelated turn \"{q}\": no block")
    recurrent = on_plain[1]["prefix"]["recurrent"]
    for i in (1, 2):   # plain turn i comes right after asking turn i-1
        before, after = on_ask[i - 1]["prefix"], on_plain[i]["prefix"]
        if recurrent:
            # The checkpoint at the end of the recall turn's user message: the next turn restores it and reads the reply and its own
            # question only. What is read again is the reply and the template markers after the user message (30 tokens allowed for the markers).
            reads_block = after["reused"] < before["total"] - 30
            check(after["mode"] == "checkpoint" and not reads_block,
                  f"the turn after recall turn {i} does not read the block again (reused {after['reused']} of the recall turn's {before['total']} prompt tokens)")
        else:
            check(after["mode"] != "full" and after["reused"] >= before["total"],
                  f"the turn after recall turn {i} reuses its prompt in full (reused {after['reused']} of {after['total']}, the recall turn's prompt was {before['total']})")
    ft = lambda ts: statistics.median(t["firstTokenMs"] for t in ts)
    print(f"REPORT first token, nothing recalled: {ft(on_plain[:1]):.0f} ms with recall on, {ft(off_plain[:1]):.0f} ms with it off")
    print(f"REPORT first token, the turn after a recall turn: {ft(on_plain[1:]):.0f} ms on, {ft(off_plain[1:]):.0f} ms off")
    print(f"REPORT first token, a turn with a block: {ft(on_ask):.0f} ms on, {ft(off_ask):.0f} ms off")
    moods(ev, "02-on", 6)
    json.dump({"firstTokenMs": {"afterRecallOn": ft(on_plain[1:]), "afterRecallOff": ft(off_plain[1:]), "askOn": ft(on_ask), "askOff": ft(off_ask)},
               "blockTokens": [t["recall"]["tokens"] for t in on_ask],
               "recallMs": [round(t["recall"]["totalMs"], 1) for t in on_plain + on_ask]}, open(f"{ev}/local-summary.json", "w"), indent=1)

# One question about two saved facts: both exchanges are hits, so the wait decides how many of them the block holds.
BOTH = "What do I call my beagle and when is Dana getting married?"

def smallwait(one_path, big_path):
    """The wait that fits one exchange but not both: the middle between their measured block sizes, at the measured read speed."""
    one, big = load(one_path), load(big_path)
    if big["tokens"] <= one["tokens"]:
        print(f"no wait fits between one exchange ({one['tokens']} tokens) and both ({big['tokens']} tokens): the two blocks are the same size", file=sys.stderr)
        sys.exit(1)
    print(round((one["tokens"] + big["tokens"]) / 2 / big["readSpeed"], 3))

def timebound(ev, name="05"):
    big, small = load(f"{ev}/{name}-big.json"), load(f"{ev}/{name}-small.json")
    v, wait_small = small.get("readSpeed"), small.get("waitSeconds")
    check(big["used"] >= 4, f"{name}: a long wait: the block holds both exchanges ({big['used']} lines, {big['tokens']} tokens of {big['ceiling']})")
    if not v:
        check(small["ceiling"] == small["freeCells"] and small["used"] == big["used"], f"{name}: no read speed measured yet: only the free cells bound the block")
        return
    limit = int(v * wait_small)
    check(small["ceiling"] == min(small["freeCells"], limit), f"{name}: the ceiling is the smaller of the free cells ({small['freeCells']}) and {v:.0f} tok/s x {wait_small} s")
    check(0 < small["used"] < big["used"] and small["tokens"] <= limit, f"{name}: a short wait: fewer hits ({small['used']} of {big['used']} lines), {small['tokens']} tokens, at most {limit}")
    check(big["tokens"] > small["tokens"], f"{name}: a larger wait gives more ({big['tokens']} tokens against {small['tokens']})")

def remote(ev):
    for i, (q, fact) in enumerate(ASK):
        t, s = load(f"{ev}/04-ask-{i}.json"), load(f"{ev}/04-state.json")
        rec = t["recall"]
        check(t["backend"] == "remote" and s["llm"]["remote"]["outcome"] == "ok" and s["llm"]["sampling"]["temperature"] == 0 and rec["used"] > 0, f"Mac server, recall on, \"{q}\": answered by the server, with a block")
        msgs = json.loads(load(f"{ev}/04-body-{i}.json")["body"])["messages"]
        check(any(m["role"] == "user" and m["content"] == rec["block"] + "\n" + q for m in msgs), f"Mac server, recall on, \"{q}\": the request's user message is the block RecallBlock rendered for those hits, then the question")
        check(fact in t["reply"].lower(), f"Mac server, recall on, \"{q}\": the reply holds \"{fact}\"")
    off = load(f"{ev}/04-off-ask-0.json")
    off_body = load(f"{ev}/04-off-body.json")["body"]
    # Plan 4.11 (context-plan.md, "recall off, tool on"): the memory tool is always on; with recall off the model may call `search_memory` and use the
    # fact. So with recall off the fact reaches the reply ONLY through a `search_memory` call in the request's history.
    off_msgs = json.loads(off_body)["messages"]
    call_ids = {c["id"] for m in off_msgs for c in m.get("tool_calls", []) if c["function"]["name"] == "search_memory"}
    results = " ".join(str(m.get("content", "")) for m in off_msgs if m.get("role") == "tool" and m.get("tool_call_id") in call_ids).lower()
    if call_ids:
        check(ASK[0][1] in results, f"Mac server, recall off, \"{ASK[0][0]}\": the model called search_memory and its result holds \"{ASK[0][1]}\" (the fact came by the tool)")
    else:
        check(ASK[0][1] not in off["reply"].lower(), f"Mac server, recall off, \"{ASK[0][0]}\": no search_memory call, the reply does not hold \"{ASK[0][1]}\"")
    check("[Facts you remember" not in off_body, "with recall off the request carries no block")
    first = load(f"{ev}/04-ask-0.json")["recall"]
    check(first.get("readSpeed") is None and first["ceiling"] == first["freeCells"], "before one remote turn is measured only the free cells bound the block")
    later = load(f"{ev}/04-ask-2.json")["recall"]
    check(later.get("readSpeed") is not None, f"after remote turns the endpoint's read speed is measured ({later.get('readSpeed')} tok/s)")
    exact_on, exact_off = load(f"{ev}/04-exact-on.json"), load(f"{ev}/04-exact-off.json")
    check(exact_on["backend"] == "remote" and "0142" in exact_on["recall"]["block"] and exact_on["recall"]["termRows"],
          "Mac server: the name \"Zbigniew\" asked alone is recalled by the term-kind rule")
    check(exact_off["recall"].get("skipped") == "off", "Mac server: the same word with recall off: no block")
    for i, q in enumerate(PLAIN_TURNS):
        t = load(f"{ev}/04-plain-{i}.json")
        check(t["recall"]["used"] == 0, f"Mac server, unrelated turn \"{q}\": no block")
    timebound(ev, "04-t")
    moods(ev, "04", 3)

def hubcost(ev, dst):
    """The phone's cost of the running hub sum (harness `hub_cost`): per write, per delete, per recall scan with the gap decision, per rebuild."""
    out = {"what": "harness hub_cost on the iPhone", "perRows": {}}
    for n in (4000, 40000):
        r = load(f"{ev}/01-cost-{n}.json")
        out["perRows"][str(n)] = r
        print(f"REPORT phone, {n} rows: write {r['writeMs']:.2f} ms, delete {r['deleteMs']:.2f} ms, recall scan and decision {r['queryMs']:.1f} ms, sums rebuilt {r['rebuildSumsMs']:.0f} ms")
    json.dump(out, open(dst, "w"), indent=1)

if __name__ == "__main__":
    cmd = sys.argv[1]
    if cmd == "seed":
        print(json.dumps({"turns": [{"role": "user" if i % 2 == 0 else "assistant", "text": t, "daysAgo": 20 - i * 0.2} for i, t in enumerate(rows92())]}))
    elif cmd == "probes": print(json.dumps({"texts": [q["text"] for q in fixture()["queries"]], "survey": 5}))
    elif cmd == "ask": print("\n".join(q for q, _ in ASK))
    elif cmd == "dumpargs": print(json.dumps(committed_args()))
    elif cmd == "drift": drift(sys.argv[2], sys.argv[3])
    elif cmd == "hubcost": hubcost(sys.argv[2], sys.argv[3])
    elif cmd == "phone": phone(sys.argv[2], sys.argv[3])
    elif cmd == "local": local(sys.argv[2])
    elif cmd == "timebound": timebound(sys.argv[2], sys.argv[3] if len(sys.argv) > 3 else "05")
    elif cmd == "smallwait": smallwait(sys.argv[2], sys.argv[3])
    elif cmd == "remote": remote(sys.argv[2])
    sys.exit(1 if fails else 0)
