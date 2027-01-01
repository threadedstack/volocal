"""Client for the Mac's Qwen3.5-9B llama-server (http://127.0.0.1:8090, alias `local`). Every call is cached on disk by its request, so a
stage that is stopped and started again does not repeat finished calls."""
import hashlib, json, os, threading, time, urllib.request
from concurrent.futures import ThreadPoolExecutor

BASE = os.environ.get("DATASET_LLM", "http://127.0.0.1:8090")
CACHE = os.environ.get("DATASET_CACHE", os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "build", "dataset-cache"))
_lock = threading.Lock()


def chat(messages, temperature=0.8, max_tokens=900, seed=None, schema=None, top_p=0.95, top_k=40, min_p=0.05):
    body = {"model": "local", "messages": messages, "temperature": temperature, "top_p": top_p, "top_k": top_k, "min_p": min_p,
            "max_tokens": max_tokens, "stream": False, "cache_prompt": True, "chat_template_kwargs": {"enable_thinking": False}}
    if seed is not None:
        body["seed"] = seed
    if schema is not None:
        body["response_format"] = {"type": "json_schema", "json_schema": {"name": "out", "strict": True, "schema": schema}}
    key = hashlib.sha256(json.dumps(body, sort_keys=True).encode()).hexdigest()
    path = os.path.join(CACHE, key[:2], key + ".json")
    if os.path.exists(path):
        with open(path) as f:
            return json.load(f)["text"]
    for attempt in range(4):
        try:
            req = urllib.request.Request(BASE + "/v1/chat/completions", data=json.dumps(body).encode(), headers={"Content-Type": "application/json"})
            r = json.load(urllib.request.urlopen(req, timeout=900))
            text = r["choices"][0]["message"]["content"].strip()
            break
        except Exception as e:  # server busy or restarting: wait and retry
            if attempt == 3:
                raise
            time.sleep(5 * (attempt + 1))
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with _lock:
        with open(path, "w") as f:
            json.dump({"text": text}, f)
    return text


def chat_json(messages, schema, **kw):
    return json.loads(chat(messages, schema=schema, **kw))


def pmap(fn, items, workers=6):
    """Ordered parallel map over the server's two slots; a failing item gives None (printed), never stops the stage."""
    def run(x):
        try:
            return fn(x)
        except Exception as e:
            print("FAILED", repr(x)[:80], repr(e)[:200], flush=True)
            return None
    with ThreadPoolExecutor(workers) as ex:
        return list(ex.map(run, items))
