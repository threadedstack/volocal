"""Stage `answers`: the 9B writes the spoken answer of every speak scene (mood tag first, one or two sentences, second person, about the one
reason), and the follow-up turns; validate.check_spoken decides, and a failed draft is written again (new seed, rising temperature)."""
import json, os, random, re, sys
import llm
from pools import MOODS, weekday
from validate import check_spoken, clean_text

SYSTEM = "You write the one line a friendly, warm desk companion says out loud to the person it lives with. Reply with that line only."
OBJ = {"type": "object", "properties": {"user": {"type": "string"}, "reply": {"type": "string"}}, "required": ["user", "reply"], "additionalProperties": False}


def prompt(m, rendered_facts=None):
    when = m["now"]
    wd = weekday(__import__("datetime").datetime.strptime(when, "%Y-%m-%d %H:%M"))
    hhmm = __import__("datetime").datetime.strptime(when, "%Y-%m-%d %H:%M").strftime("%-I:%M %p").lower()
    ex = ", ".join(m["moods"])
    lines = [f"It is {wd} {hhmm}. {m['focus']}"]
    if m["name"]:
        lines.append(f"The user's name is {m['name']}. You may use it once, as a direct address (\"{m['name']}, ...\"), or not at all.")
    if m["rules"]:
        lines.append("The user's rules for what you say: " + " ".join(m["rules"]))
    if rendered_facts and m["reason"] in ("curious", "glance_hobby", "moment", "agenda_place"):
        lines.append("What you know about them: " + "; ".join(rendered_facts[:3]) + ".")
    body = "\n".join(lines)
    return [{"role": "system", "content": SYSTEM},
            {"role": "user", "content": f"""{body}

Write exactly what the companion says out loud to the user:
- Start with the mood tag [mood:NAME] where NAME suits the feeling (for example {ex}; any of: {' '.join(MOODS)}).
- Then one or two short sentences, at most 30 words in all, spoken to the user in the second person ("you"), about that one thing only.
- No markdown, no asterisks, no emoji, no quotation marks.
- Do not mention a report, notes, sensors, a camera, a microphone, or what you noticed, saw, heard or overheard.
- Do not say you will remind or ask later, and do not say you are waiting.
- Never talk about the user in the third person.
- Do not invent facts that are not given above. If the user asked something, answer it yourself; never repeat their question back.
{('- ' + m['style'] + chr(10)) if m.get('style') else ''}Line:"""}]


def clean(txt):
    t = txt.strip().split("\n")[0].strip()
    t = re.sub(r"^(Line:\s*)", "", t).strip().strip('"').strip()
    return t


def write(m, facts):
    for attempt in range(14):
        t = clean(llm.chat(prompt(m, facts), temperature=min(1.0, 0.7 + 0.03 * attempt), max_tokens=90, seed=hash_seed(m["id"]) + attempt))
        why = check_spoken(t, m["name"], m["rules"], must_any=m["must_any"])
        if why is None:
            return t, attempt
    # a draft that is right except for the reason keyword: ask once more without the keyword rule so the failure is visible in the log
    print("NO VALID ANSWER", m["id"], m["reason"], why, "|", t, flush=True)
    return None, 99


def hash_seed(s):
    return sum(ord(ch) * (i + 1) for i, ch in enumerate(s)) % 100000


def follow(m, answer):
    p = [{"role": "system", "content": "You write short realistic dialogue. Reply with JSON only."},
         {"role": "user", "content": f"""A friendly desk companion just said this to {m['name'] or 'the person it lives with'}: "{answer.split('] ', 1)[1]}"
Write what the person says back (natural, short, under 18 words, spoken to the companion), and the companion's reply: begin with a mood tag [mood:NAME] (NAME from: {' '.join(MOODS)}), then one or two short sentences to the person in the second person, no markdown, no emoji, never mentioning notes, reports, a camera or a microphone, never third person about the person.
Return JSON {{"user": "...", "reply": "..."}}."""}]
    for attempt in range(8):
        try:
            d = llm.chat_json(p, OBJ, temperature=0.8 + 0.02 * attempt, max_tokens=140, seed=hash_seed(m["id"]) + 500 + attempt)
        except Exception:
            continue
        if clean_text(d["user"], 24) and check_spoken(d["reply"], m["name"], m["rules"], min_words=3) is None:
            return {"user": d["user"].strip(), "reply": d["reply"].strip()}
    return None


def run(workdir):
    workdir = os.path.abspath(workdir)
    meta = json.load(open(os.path.join(workdir, "scenes.json")))
    speak = [m for m in meta if m["label"] == "speak"]

    def job(m):
        facts = m["mem_spec"]["facts"]
        a, att = write(m, facts)
        if not a:
            return {"id": m["id"], "answer": None}
        res = {"id": m["id"], "answer": a, "attempt": att}
        if m["after"]:
            f = follow(m, a)
            if f:
                res["after"] = f
        return res
    out = [r for r in llm.pmap(job, speak) if r]
    json.dump({r["id"]: r for r in out}, open(os.path.join(workdir, "answers.json"), "w"), indent=1)
    print("answers: %d of %d speak scenes have a valid answer, %d with a follow-up" % (sum(1 for r in out if r["answer"]), len(speak), sum(1 for r in out if r.get("after"))))
