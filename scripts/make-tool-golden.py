#!/usr/bin/env python3
"""Produce the V04b golden prompts with llama.cpp itself (spec 4I, plan V04b).

For each model family a `llama-server --jinja --chat-template-file <the family's real GGUF template>` is started
(any small GGUF serves as the vocab host) and every scenario's OpenAI-style request is rendered by its
`/apply-template`. The result, `VolocalTests/Resources/tool-golden/tool-golden.json`, holds the request and the exact
prompt llama.cpp produced; `ToolFormatTests` asserts that our own rendering is byte-identical.

  scripts/make-tool-golden.py            # needs `brew install llama.cpp` and ~/.cache/volocal-mac/Qwen3-1.7B-Q4_K_M.gguf

Sources of the conventions the goldens encode:
  * LFM2 / LFM2.5 calls `<|tool_call_start|>[name(arg='value')]<|tool_call_end|>`, results in the `tool` role:
    https://docs.liquid.ai/lfm/key-concepts/tool-use and LFM2.5's own chat template
    https://huggingface.co/LiquidAI/LFM2.5-1.2B-Instruct/raw/main/chat_template.jinja (family `lfm25`: it renders `tool_calls`
    itself with single-quoted strings and JSON containers; family `lfm2` is an older GGUF template that ignores `tool_calls`,
    so the calls are written into the content in the same form).
  * Gemma 3 (no tool tokens): Google's gemma-cookbook, Gemma/[Gemma_3]Function_Calling_with_HF.ipynb
    https://github.com/google-gemini/gemma-cookbook/blob/main/Gemma/%5BGemma_3%5DFunction_Calling_with_HF.ipynb :
    calls wrapped in ```tool_code```, results returned in ```tool_output``` as the next user message, the Python methods listed in
    the system prompt (the ai.google.dev Gemma 3 function-calling pages are gone; see also https://www.philschmid.de/gemma-function-calling).

The vocab host's BOS is not the family's, so the leading BOS the server wrote is replaced by the real one.
"""
import json, os, subprocess, sys, time, urllib.request

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT = os.path.join(ROOT, "VolocalTests/Resources/tool-golden")
GOLDEN = os.path.join(OUT, "tool-golden.json")
HOST_MODEL = os.path.expanduser("~/.cache/volocal-mac/Qwen3-1.7B-Q4_K_M.gguf")
TEMPLATES = json.load(open(os.path.join(OUT, "tool-golden-templates.json")))
PORT = 8197

SYSTEM = "You are Volo, a friendly voice companion."
BLOCK = "{{TOOLS_BLOCK}}"   # Gemma 3: replaced by the adapter's own system block in the test

def fn(name, desc, props, required):
    return {"type": "function", "function": {"name": name, "description": desc,
            "parameters": {"type": "object", "properties": props, "required": required}}}

TOOLS = [
    fn("get_weather", "Get the weather for a city (Z\u00fcrich, caf\u00e9 \u2713).", {
        "city": {"type": "string", "description": "City name"},
        "units": {"type": "string", "enum": ["metric", "imperial"]},
        "days": {"type": "integer"}}, ["city"]),
    fn("run_code", "Run a code snippet.", {
        "lang": {"type": "string"},
        "body": {"type": "string", "description": "The code."}}, ["lang", "body"]),
    fn("rich", "Takes structured arguments.", {
        "tags": {"type": "array", "items": {"type": "string"}},
        "opts": {"type": "object", "properties": {"k": {"type": "integer"}, "z": {"type": "boolean"}}, "required": ["k"]},
        "ratio": {"type": "number"},
        "flag": {"type": "boolean"},
        "note": {"type": "string"}}, ["tags", "note"]),
]

BODY = "print(\"hi\")\nx = [1, 2]\nif x: print('</div> <b>')"
CALL_A = ("c1", "get_weather", {"city": "Paris", "units": "metric", "days": 2})
CALL_B = ("c2", "run_code", {"lang": "python", "body": BODY})
CALL_R = ("c3", "rich", {"tags": ["a", "b c"], "opts": {"k": 1, "z": True}, "ratio": 2.0, "flag": False,
                         "note": "caf\u00e9 \u2713 \"quoted\" \\ back"})
RES_A = "Paris: 18C sunny"
RES_B = "hi\n[1, 2]\n<b>done</b>"
RES_R = "ok"

def tcall(c):
    return {"id": c[0], "type": "function", "function": {"name": c[1], "arguments": json.dumps(c[2], ensure_ascii=False)}}

def tool(c, text):
    return {"role": "tool", "tool_call_id": c[0], "content": text}

def py(v):
    if isinstance(v, bool): return "True" if v else "False"
    if v is None: return "None"
    if isinstance(v, str):
        s = v.replace("\\", "\\\\").replace('"', '\\"').replace("\n", "\\n").replace("\t", "\\t").replace("\r", "\\r")
        return '"' + s + '"'
    if isinstance(v, (int, float)): return repr(v)
    if isinstance(v, list): return "[" + ", ".join(py(x) for x in v) + "]"
    if isinstance(v, dict): return "{" + ", ".join(py(k) + ": " + py(x) for k, x in v.items()) + "}"

def pycall(c):
    return c[1] + "(" + ", ".join(k + "=" + py(v) for k, v in c[2].items()) + ")"

def lfm2lit(v):
    # LFM2.5's template (`format_arg_value`): strings in single quotes, containers as JSON, else Python str().
    if isinstance(v, str):
        return "'" + v.replace("\\", "\\\\").replace("'", "\\'").replace("\n", "\\n").replace("\r", "\\r") + "'"
    if isinstance(v, (list, dict)): return json.dumps(v, ensure_ascii=False)
    return py(v)

def lfm2call(c):
    return c[1] + "(" + ", ".join(k + "=" + lfm2lit(v) for k, v in c[2].items()) + ")"

def calls_of(m):
    return [(c["id"], c["function"]["name"], json.loads(c["function"]["arguments"])) for c in m["tool_calls"]]

def standard(family):
    """The logical conversations, OpenAI style (what the app hands the format)."""
    one = family in ("llama", "gemma3")
    calls = [CALL_A] if one else [CALL_A, CALL_B]
    results = {"c1": RES_A, "c2": RES_B, "c3": RES_R}
    imgresults = dict(results, c1="{{MEDIA}}" + RES_A)
    sysmsg = {"role": "system", "content": SYSTEM}
    user1 = {"role": "user", "content": "What is the weather in Paris, and run a snippet."}
    reply = {"role": "assistant", "content": "It is sunny and 18 degrees."}
    user2 = {"role": "user", "content": "Thanks. And now something richer."}
    step = [sysmsg, user1, {"role": "assistant", "content": "", "tool_calls": [tcall(c) for c in calls]}] + \
           [tool(c, results[c[0]]) for c in calls]
    spoken = [sysmsg, user1, {"role": "assistant", "content": "Let me check.", "tool_calls": [tcall(c) for c in calls]}] + \
             [tool(c, results[c[0]]) for c in calls]
    out = {
        "spoken": {"messages": spoken, "tools": TOOLS},
        "first": {"messages": [sysmsg, user1], "tools": TOOLS},
        "after": {"messages": step, "tools": TOOLS},
        "step": {"messages": step + [reply, user2], "tools": TOOLS},
        "rich": {"messages": [sysmsg, user1, {"role": "assistant", "content": "", "tool_calls": [tcall(CALL_R)]},
                              tool(CALL_R, RES_R)], "tools": TOOLS},
    }
    if family == "qwen35":
        out["images"] = {"messages": step[:3] + [tool(c, imgresults[c[0]]) for c in calls], "tools": TOOLS}
    if family in ("qwen35", "qwen3"):
        out["after_think"] = {"messages": step, "tools": TOOLS, "chat_template_kwargs": {"enable_thinking": True}}
        out["after_nothink"] = {"messages": step, "tools": TOOLS, "chat_template_kwargs": {"enable_thinking": False}}
        out["first_think"] = {"messages": [sysmsg, user1], "tools": TOOLS, "chat_template_kwargs": {"enable_thinking": True}}
    if family == "llama":
        for sc in out.values():
            sc["chat_template_kwargs"] = {"tools_in_user_message": False, "date_string": "26 Jul 2024"}
    return out

def lfm2_plain(sc):
    msgs = []
    for m in sc["messages"]:
        if m.get("tool_calls"):
            block = "<|tool_call_start|>[" + ", ".join(lfm2call(c) for c in calls_of(m)) + "]<|tool_call_end|>"
            msgs.append({"role": "assistant", "content": m["content"] + block})   # no separator: the template writes calls right after the content
        elif m["role"] == "tool":
            msgs.append({"role": "tool", "content": m["content"]})
        else:
            msgs.append(m)
    return {"messages": msgs, "tools": sc["tools"]}

def gemma_plain(sc):
    # No tool support in the template: the adapter folds the tool section into the system turn and writes calls
    # and results as text. The golden is llama.cpp's rendering of those plain messages.
    msgs = []
    for m in sc["messages"]:
        if m["role"] == "system":
            msgs.append({"role": "system", "content": m["content"] + "\n\n" + BLOCK})
        elif m.get("tool_calls"):
            block = "```tool_code\n" + "\n".join(pycall(c) for c in calls_of(m)) + "\n```"
            msgs.append({"role": "assistant", "content": (m["content"] + "\n" if m["content"] else "") + block})
        elif m["role"] == "tool":
            msgs.append({"role": "user", "content": "```tool_output\n" + m["content"] + "\n```"})
        else:
            msgs.append(m)
    return {"messages": msgs, "tools": []}

def scenarios(family):
    out = {}
    for name, sc in standard("lfm2" if family == "lfm25" else family).items():
        if family == "lfm2": out[name] = {"request": lfm2_plain(sc), "logical": sc}
        elif family == "gemma3": out[name] = {"request": gemma_plain(sc), "logical": sc}
        else: out[name] = {"request": sc}
    return out

def post(path, body):
    r = urllib.request.urlopen(urllib.request.Request("http://127.0.0.1:%d%s" % (PORT, path), json.dumps(body).encode()), timeout=60)
    return json.load(r)

def main():
    golden = {"_comment": "Rendered by llama.cpp (llama-server --jinja, /apply-template) with each family's real chat template; "
                          "regenerate with scripts/make-tool-golden.py. BOS replaced by the family's real one."}
    for fam, t in TEMPLATES.items():
        if fam.startswith("_"): continue
        path = os.path.join(ROOT, "build", "tool-golden-%s.jinja" % fam)
        os.makedirs(os.path.dirname(path), exist_ok=True)
        open(path, "w").write(t["chatTemplate"])
        srv = subprocess.Popen(["llama-server", "-m", HOST_MODEL, "--jinja", "-c", "256", "-ngl", "0", "--port", str(PORT),
                                "--chat-template-file", path], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            for _ in range(90):
                try:
                    if json.load(urllib.request.urlopen("http://127.0.0.1:%d/health" % PORT, timeout=2)).get("status") == "ok": break
                except Exception: time.sleep(1)
            host_bos = post("/props", {}) if False else json.load(urllib.request.urlopen("http://127.0.0.1:%d/props" % PORT)).get("bos_token", "")
            scs = scenarios(fam)
            golden[fam] = {}
            for name, sc in scs.items():
                req = sc["request"]
                body = dict(req)
                if not body.get("tools"): body.pop("tools", None)
                prompt = post("/apply-template", body)["prompt"]
                bos = t.get("bosToken") or ""
                if "bos_token" in t["chatTemplate"] and host_bos and prompt.startswith(host_bos):
                    prompt = bos + prompt[len(host_bos):]
                golden[fam][name] = dict(sc, prompt=prompt)
            print(fam, list(scs))
        finally:
            srv.terminate(); srv.wait()
    json.dump(golden, open(GOLDEN, "w"), indent=1, ensure_ascii=False)

main()
