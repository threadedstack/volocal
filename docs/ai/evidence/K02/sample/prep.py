import sys, json, random
sys.dont_write_bytecode=True
sys.path.insert(0, "/private/tmp/claude-501/-Users-lancetipton-keg-hub-external-apps-volocal/ec7af434-c569-4d9c-bba0-8ac2b142b07b/scratchpad/packs")
import measure as m
rng = random.Random(m.SEED)
L4 = m.load_list(4); l4all = sorted({t for v in L4.values() for t in v})
s4 = rng.sample(l4all, m.N)
arts=[]
for t in s4:
    r = m.extract(t, False); txt=r["text"]
    if not txt.strip(): continue
    ps = m.passages(txt)
    ri = m.extract(t, True)["text"]
    arts.append(dict(title=r["title"], passages=ps, intro=ri))
json.dump(arts, open("articles.json","w"))
n=sum(len(a["passages"]) for a in arts); print(len(arts), n)
