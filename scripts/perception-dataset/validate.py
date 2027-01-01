"""Validation rules for the model-written pieces: spoken answers, the free-text banks and reflection outputs."""
import json, re
from pools import MOODS

# The 12 probe scenarios stay out of the dataset: nothing close to them in any text.
PROBE = re.compile(
    r"presentation|guitar|chord|\bmiso\b|\bjazz\b|\bsnow|mountain|where (should (we|i)|shall (we|i)|to) (go|eat)|what a day|\bugh\b|"
    r"call(ing)? (my |your |his |her |their )?(mom|mum|mother)\b|focus for the next|\b(two|2) hours?\b|reading\b.*\b(couch|sofa)|\b(couch|sofa)\b.*\breading\b|\bf chord", re.I)
# The planner's own filter (the scenes are planned with it so that their order stays fixed); PROBE above is the strict one applied to every text again when the files are written.
PROBE_PLAN = re.compile(
    r"presentation|guitar|chord|\bmiso\b|\bjazz\b|\bsnow|mountain|where (should|to|shall) (we|i) (go|eat)|what a day|\bugh\b|"
    r"call (my |his |her |their )?mom\b|focus for the next two hours|two hours|reading a book on the couch|\bf chord", re.I)
# Words that narrate the report or promise to speak later: a spoken answer never has them.
NARRATION = ["i noticed", "i can see", "i see that", "i see you", "i saw that", "i overheard", "i heard that", "i heard you", "situation", "the report", "my report",
             "according to", "my sensors", "my senses", "the agenda", "my agenda", "on my list", "i was waiting", "i've been waiting", "i have been waiting",
             "remind you later", "i'll wait", "i will wait", "check back", "bring it up later", "i'll mention", "i'll bring", "i'll ask later", "last glance",
             "the camera", "the microphone", "my camera", "overheard", "my notes", "noted that", "as an ai", "i am an ai", "language model", "unprompted", "reminder:"]
NARRATION_RE = re.compile(r"\bi (notice[d]?|saw|see|spotted|heard|hear|looked|observed|sense[d]?)\b|\bi'm (noticing|seeing|hearing)\b", re.I)
TAG = re.compile(r"^\[mood:([a-z]+)(?::([123]))?\]\s*")
ASCII_OK = re.compile(r"^[\x20-\x7e’‘“”—–éèáñüöäç]*$")


def sentences(s):
    return [x for x in re.split(r"(?<=[.!?])\s+", s.strip()) if x.strip()]


def name_ok(text, name):
    """The user's name only as an address ("Maya, ...", "..., Maya."), never as a third person."""
    if not name:
        return True
    for m in re.finditer(r"\b%s\b" % re.escape(name), text):
        before, after = text[:m.start()].rstrip(), text[m.end():].lstrip()
        if after.startswith("'s") or text[m.end():m.end() + 2] == "'s":
            return False
        vocative_before = before == "" or before.endswith((",", "]", ".", "!", "?"))
        vocative_after = after == "" or after[0] in ",.!?"
        if not (vocative_after and (vocative_before or before.endswith(("hey", "Hey", "Hi", "hi", "Morning", "morning")))) and not (vocative_after and before.endswith(",")):
            return False
    return True


def check_spoken(ans, name=None, rules=(), min_words=5, max_words=48, must_any=()):
    """None when `ans` is a valid spoken answer, else the reason it is not."""
    if not isinstance(ans, str):
        return "not a string"
    m = TAG.match(ans)
    if not m:
        return "no mood tag first"
    if m.group(1) not in MOODS:
        return "mood %s is not one of the 33" % m.group(1)
    body = ans[m.end():].strip()
    if "[" in body or "]" in body:
        return "a second tag or brackets"
    if not ASCII_OK.match(body):
        return "emoji or odd characters"
    if re.search(r"[*#`_>\\|]|^\s*-", body):
        return "markdown"
    n = len(sentences(body))
    if n < 1 or n > 2:
        return "%d sentences" % n
    words = len(body.split())
    if words < min_words or words > max_words:
        return "%d words" % words
    low = body.lower()
    for w in NARRATION:
        if w in low:
            return "narration word: " + w
    if NARRATION_RE.search(body):
        return "narrates what it noticed"
    if re.search(r"\bthe user\b", low):
        return "third person about the user"
    if re.search(r"\b(he|she|they) (is|was|has|had|needs|wants|said|asked)\b", low) and not re.search(r"\byou\b", low):
        return "third person"
    if not name_ok(body, name):
        return "the user's name in the third person"
    if not re.search(r"\b(you|your|you're|you've|you'd|you'll|yours|yourself)\b", low) and not body.rstrip().endswith("?"):
        # a spoken line to the user is addressed to them: "you" somewhere, or a question
        if not re.match(r"^[A-Z][a-z]+,", body) and not re.match(r"^(good|morning|evening|hey|hi|hello|welcome|happy|congrat|ah|oh|well|wow|nice|sure|yes|no|okay|ok|thanks|thank)\b", low):
            return "not addressed to the user"
    if PROBE.search(body):
        return "probe topic"
    if must_any and not any(w.lower() in low for w in must_any):
        return "does not mention the reason"
    for r in rules:
        v = rule_violation(r, body)
        if v:
            return "rule: " + v
    return None


def rule_violation(rule, body):
    r = rule.lower()
    if "exclamation" in r and "!" in body:
        return "exclamation mark"
    if "one sentence" in r and len(sentences(body)) > 1:
        return "more than one sentence"
    if "under 15 words" in r and len(body.split()) >= 15:
        return "15 words or more"
    if "never mention my job" in r and re.search(r"\b(work|job|shift|office|boss|colleague)", body.lower()):
        return "mentions the job"
    m = re.search(r"call me (\w+)", r)
    if m and m.group(1).lower() not in body.lower():
        return "does not use the nickname"
    if "never ask a question" in r and "?" in body:
        return "asks a question"
    return None


def check_history_assistant(s):
    m = TAG.match(s or "")
    return bool(m and m.group(1) in MOODS and len(sentences(s[m.end():])) <= 3 and ASCII_OK.match(s[m.end():].strip() or "x"))


def clean_text(s, max_words=40):
    """A banked line: one line, plain, no probe topics."""
    if not isinstance(s, str):
        return False
    s = s.strip()
    return bool(s) and len(s.split()) <= max_words and "\n" not in s and not PROBE.search(s) and bool(ASCII_OK.match(s)) and "*" not in s


# ---- reflections -------------------------------------------------------------------------------------------------------------------------
VAGUE = re.compile(r"\b(later|soon|sometime|someday|eventually|next week|next month|this week|this month|at some point|when (he|she|they) (has|have) time|"
                   r"tomorrow|today|tonight|this (morning|afternoon|evening)|in the (morning|afternoon|evening))\b", re.I)
DATE = re.compile(r"\b20\d\d-\d\d-\d\d\b")
CLOCK = re.compile(r"\b\d{1,2}:\d\d (am|pm)\b")
CONDITION = re.compile(r"\b(home|house|flat|apartment|office|kitchen|living room|desk|laptop|door|alone|present|arrives?|leaves?|wakes?|awake|"
                       r"finish(es|ed)?|ends?|starts?|call|meeting|talking|visitor|guest|returns?|sits?|sitting|coffee|breakfast|dinner|lunch|"
                       r"couch|sofa|studio|garden|gym|shop|school|bedroom|back)\b", re.I)
MOODY = re.compile(r"\b(feel(s|ing)?|mood|ready|up to|time to|has time|have time|free time|willing|interested|convenient|a while|luck|wants?|likes?|comfortable|good time)\b", re.I)


def when_ok(w, now=None):
    """A condition a situation report shows: a clock time with its real date, a place, who is present, or an event; nothing vague or about a mood."""
    import datetime as dt
    if not isinstance(w, str) or not w.strip() or len(w) > 140 or MOODY.search(w):
        return False
    d, c = DATE.search(w), CLOCK.search(w)
    if d and c:
        try:
            day = dt.datetime.strptime(d.group(0), "%Y-%m-%d")
        except ValueError:
            return False
        names = re.findall(r"\b(Monday|Tuesday|Wednesday|Thursday|Friday|Saturday|Sunday)\b", w)
        if any(n != ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"][day.weekday()] for n in names):
            return False
        if now is not None and day.date() < now.date():
            return False
        return not VAGUE.search(DATE.sub("", w))
    if d or c:
        return False   # half a time: a date without a clock time, or a clock time without its date
    return bool(CONDITION.search(w)) and not VAGUE.search(w)


FACT_BAD = re.compile(r"^(the user|user|he |she |they |their |his |her )", re.I)


def check_reflection(out, name=None, known_facts=(), today=None):
    import datetime as dt
    """None when `out` (the parsed JSON object) is a valid reflection output, else why not (same rules as ReflectionPrompt.parse, plus the content rules)."""
    if not isinstance(out, dict) or not isinstance(out.get("intentions"), list):
        return "no intentions list"
    if set(out.keys()) - {"intentions", "facts", "questions_i_am_curious_about"}:
        return "extra keys"
    for k in ("facts", "questions_i_am_curious_about"):
        if not isinstance(out.get(k, []), list) or not all(isinstance(x, str) and x.strip() for x in out.get(k, [])):
            return k + " is not a list of strings"
    for i in out["intentions"]:
        if not isinstance(i, dict) or not all(isinstance(i.get(k), str) and i.get(k).strip() for k in ("what", "when", "why")):
            return "an intention without what/when/why"
        if not when_ok(i["when"], today):
            return "when is not report-visible: " + i["when"]
        if len(i["what"].split()) > 30 or len(i["why"].split()) > 30:
            return "too long"
        if PROBE.search(json.dumps(i)):
            return "probe topic"
    for f in out.get("facts", []):
        if FACT_BAD.search(f) or (name and re.match(r"^%s\b" % re.escape(name), f)):
            return "fact in the third person: " + f
        if len(f.split()) > 22:
            return "fact too long"
        if any(f.lower().rstrip(".") == k.lower().rstrip(".") for k in known_facts):
            return "fact already known"
    for q in out.get("questions_i_am_curious_about", []):
        if len(q.split()) > 25:
            return "question too long"
    if len(out["intentions"]) > 6 or len(out.get("facts", [])) > 6 or len(out.get("questions_i_am_curious_about", [])) > 5:
        return "too many entries"
    return None
