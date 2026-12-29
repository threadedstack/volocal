import json, sqlite3, os, time, statistics, sys, re
sys.dont_write_bytecode=True
import importlib
SRC=open("/Users/lancetipton/keg-hub/external/apps/volocal/Volocal/Memory/TimelineSearch.swift").read()
STOP=set(re.findall(r'"([a-z]+)"', re.search(r"stopWords: Set<String> = \[(.*?)\n    \]", SRC, re.S).group(1)))
def fts(text):
    seen,t=set(),[]
    for w in re.split(r"[^0-9a-z]+", text.lower()):
        if w and w not in STOP and w not in seen: seen.add(w); t.append(w)
    return " OR ".join('"%s"*'%w if i==len(t)-1 else '"%s"'%w for i,w in enumerate(t)) if t else None
arts=json.load(open("articles.json")); P=[p for a in arts for p in a["passages"]]
Q=json.load(open("questions.json"))
REP=52; path="big.db"
if os.path.exists(path): os.remove(path)
db=sqlite3.connect(path); db.execute("PRAGMA journal_mode=OFF"); db.execute("PRAGMA synchronous=OFF")
db.execute("CREATE VIRTUAL TABLE t USING fts5(text, tokenize='porter unicode61')")
t0=time.time(); n=0
db.execute("BEGIN")
for r in range(REP):
    db.executemany("INSERT INTO t(rowid,text) VALUES(?,?)",((n+i+1,p) for i,p in enumerate(P))); n+=len(P)
db.commit(); build=time.time()-t0
db.execute("PRAGMA wal_checkpoint"); 
size=os.path.getsize(path)
print("rows",n,"build s",build,"rows/s",n/build,"size MB",size/1e6)
qs=[fts(q["q"]) for q in Q]
out=dict(rows=n,build_s=build,rows_per_s=n/build,db_bytes=size)
for lim in (200,1000):
    for q in qs: list(db.execute("SELECT rowid FROM t WHERE t MATCH ? ORDER BY rank LIMIT ?",(q,lim)))  # warm-up pass
    ts=[]
    for rep in range(2):
        for q in qs:
            a=time.perf_counter(); list(db.execute("SELECT rowid FROM t WHERE t MATCH ? ORDER BY rank LIMIT ?",(q,lim))); ts.append((time.perf_counter()-a)*1000)
    ts.sort(); out[f"limit{lim}"]=dict(median=statistics.median(ts),p95=ts[int(.95*len(ts))-1],max=ts[-1],n=len(ts))
    print(lim,out[f"limit{lim}"])
json.dump(out,open("timing.json","w"),indent=1)
