import json, re, sqlite3, sys, os, numpy as np, time, statistics
import emb
sys.dont_write_bytecode=True
HERE=os.path.dirname(os.path.abspath(__file__))
SRC=open("/Users/lancetipton/keg-hub/external/apps/volocal/Volocal/Memory/TimelineSearch.swift").read()
STOP=set(re.findall(r'"([a-z]+)"', re.search(r"stopWords: Set<String> = \[(.*?)\n    \]", SRC, re.S).group(1)))
def terms(text):
    seen,out=set(),[]
    for w in re.split(r"[^0-9a-z]+", text.lower()):   # alphanumerics.inverted on lowercased text; ASCII here
        if w and w not in STOP and w not in seen: seen.add(w); out.append(w)
    return out
def fts(text):
    t=terms(text)
    if not t: return None
    return " OR ".join('"%s"*'%w if i==len(t)-1 else '"%s"'%w for i,w in enumerate(t))
PREFIX="Represent this sentence for searching relevant passages: "
arts=json.load(open("articles.json")); Q=json.load(open("questions.json"))
P=[p for a in arts for p in a["passages"]]; ART=np.array([i for i,a in enumerate(arts) for _ in a["passages"]])
E=np.load("pass_vec.npy"); NA=len(arts)
# article vectors
def cut(t,n): return " ".join(t.split()[:n])
if not os.path.exists("art_vecA.npy"):
    import subprocess
    def ntok(t):
        r=subprocess.run(["llama-tokenize","-m","bge.gguf","--ids","--no-bos","-p",t],capture_output=True,text=True)
        return len(json.loads(r.stdout.strip().splitlines()[-1]))
    txt=[];shr=0
    for a in arts:
        n=330; t=f'{a["title"]}. {cut(a["intro"],n)}'
        while ntok(t)+2>510: n=int(n*.95); t=f'{a["title"]}. {cut(a["intro"],n)}'; shr+=1
        txt.append(t)
    print("article-vector-A texts shrunk below 330 words:",shr)
    np.save("art_vecA.npy", emb.embed_file(emb.GG, txt))
    np.save("q_vec.npy", emb.embed_file(emb.GG,[PREFIX+q["q"] for q in Q]))
VA=np.load("art_vecA.npy"); QV=np.load("q_vec.npy")
VB=np.zeros((NA,384),np.float32)
for i in range(NA): VB[i]=E[ART==i].mean(0)
VB/=np.linalg.norm(VB,axis=1,keepdims=True)
# FTS
db=sqlite3.connect(":memory:")
db.execute("CREATE VIRTUAL TABLE t USING fts5(text, tokenize='porter unicode61')")
db.executemany("INSERT INTO t(rowid,text) VALUES(?,?)",[(i,p) for i,p in enumerate(P,1)])
K=200
def Tq(q,k=K):
    m=fts(q)
    if not m: return []
    return [r[0]-1 for r in db.execute("SELECT rowid FROM t WHERE t MATCH ? ORDER BY rank LIMIT ?",(m,k))]
def rrf(lists,k=60):
    s={}
    for l in lists:
        for r,x in enumerate(l,1): s[x]=s.get(x,0)+1.0/(k+r)
    return s
def top(s,n): return sorted(s.items(), key=lambda kv:(-kv[1],kv[0]))[:n]
CS=QV@E.T            # 60 x Npass
CA={"A":QV@VA.T,"B":QV@VB.T}
answerable=[i for i,q in enumerate(Q) if q["kind"]=="answerable"]
def contains(q,p): return q["answer"] in P[p]
def run(qi, mode, vec=None, N=None, ak="fused"):
    """returns (final top list [(p,score)], candidates, scanned idx array)"""
    q=Q[qi]; T=Tq(q["q"])
    if mode=="M0":
        V=list(np.argsort(-CS[qi],kind="stable")); sc=rrf([T,V]); return top(sc,3),None,np.arange(len(P)),sc
    a=[]; seen=set()
    for p in T:
        x=int(ART[p])
        if x not in seen: seen.add(x); a.append(x)
    b=list(np.argsort(-CA[vec][qi],kind="stable"))
    b=[int(x) for x in b]
    if ak=="fts": ranked=a
    elif ak=="vec": ranked=b
    else: s=rrf([a,b]); ranked=[x for x,_ in sorted(s.items(), key=lambda kv:(-kv[1],kv[0]))]
    cand=set(ranked[:N])
    scan=np.nonzero(np.isin(ART,list(cand)))[0]
    V=list(scan[np.argsort(-CS[qi][scan],kind="stable")])
    Tr=[p for p in T if int(ART[p]) in cand]
    sc=rrf([Tr,V]); return top(sc,3),cand,scan,sc
def right_art(q): return next(i for i,a in enumerate(arts) if a["title"]==q["title"])
res={}
def evalcfg(name, **kw):
    h1={"intro":0,"body":0}; h3={"intro":0,"body":0}; rec={"intro":0,"body":0}
    for qi in answerable:
        q=Q[qi]; r=q["region"]; fin,cand,scan,_=run(qi,**kw); ra=right_art(q)
        ps=[p for p,_ in fin]
        h1[r]+= int(len(ps)>0 and int(ART[ps[0]])==ra and contains(q,ps[0]))
        h3[r]+= int(any(int(ART[p])==ra and contains(q,p) for p in ps))
        rec[r]+= int(cand is None or ra in cand)
    res[name]=dict(h1=h1,h3=h3,rec=rec); return res[name]
evalcfg("M0",mode="M0")
for vec in "AB":
    for ak in ("fused","vec"):
        for N in (3,5,10,20): evalcfg(f"M1-{vec}-{ak}-N{N}",mode="M1",vec=vec,N=N,ak=ak)
for N in (3,5,10,20): evalcfg(f"M1-fts-N{N}",mode="M1",vec="A",N=N,ak="fts")
# FTS-only, vector-only
fo={"intro":0,"body":0}; vo={"intro":0,"body":0}; fo1={"intro":0,"body":0}; vo1={"intro":0,"body":0}; tcount=[]
for qi in answerable:
    q=Q[qi]; r=q["region"]; ra=right_art(q); T=Tq(q["q"]); tcount.append(len(T))
    fo[r]+=int(any(int(ART[p])==ra and contains(q,p) for p in T[:3])); fo1[r]+=int(bool(T) and int(ART[T[0]])==ra and contains(q,T[0]))
    V=np.argsort(-CS[qi],kind="stable")[:3]
    vo[r]+=int(any(int(ART[p])==ra and contains(q,p) for p in V)); vo1[r]+=int(int(ART[V[0]])==ra and contains(q,V[0]))
res["FTS-only"]=dict(h1=fo1,h3=fo); res["VEC-only"]=dict(h1=vo1,h3=vo)
def row(n,r):
    h1,h3=r["h1"],r["h3"]; rc=r.get("rec")
    f=lambda d:f'{d["intro"]+d["body"]}/40 ({d["intro"]}i {d["body"]}b)'
    return f"| {n} | {f(h1)} | {f(h3)} | "+(f'{rc["intro"]+rc["body"]}/40 ({rc["intro"]}i {rc["body"]}b)' if rc else "-")+" |"
lines=["| config | hit@1 | hit@3 | stage-1 recall@N |","|---|---|---|---|"]+[row(n,r) for n,r in res.items()]
open("table1.md","w").write("\n".join(lines)); print("\n".join(lines))
print("T size for answerable queries: min/med/max",min(tcount),statistics.median(tcount),max(tcount))
# off-topic verification via FTS: the key entity must not occur
key={"sourdough","tonsillitis","guernica","gatsby","kangaroo","skateboard","bitcoin","lasagna","bagpipes","crossword"}
for k in key:
    n=db.execute("SELECT count(*) FROM t WHERE t MATCH ?",('"%s"*'%k[:6],)).fetchone()[0]; print("offtopic FTS",k,n)
json.dump(res,open("results_table1.json","w"),indent=1)
# best M1 config
cands=[n for n in res if n.startswith("M1") and "-fused-" in n]
def score(n): r=res[n]; return (sum(r["h3"].values()),sum(r["h1"].values()),-int(n.split("N")[-1]))
best=max(cands,key=score); print("best",best)
vec=best.split("-")[1]; N=int(best.split("N")[-1])
def ts_in(pidx,term,last):
    m='"%s"*'%term if last else '"%s"'%term
    return db.execute("SELECT 1 FROM t WHERE t MATCH ? AND rowid=?",(m,pidx+1)).fetchone() is not None
rows=[]
for qi,q in enumerate(Q):
    fin,cand,scan,sc=run(qi,mode="M1",vec=vec,N=N,ak="fused")
    if not fin: rows.append(dict(i=qi,kind=q["kind"],empty=True)); continue
    p1=fin[0][0]; c=CS[qi][scan]; ts=terms(q["q"])
    cov=sum(ts_in(p1,w,i==len(ts)-1) for i,w in enumerate(ts))/max(1,len(ts))
    correct=(q["kind"]=="answerable" and int(ART[p1])==right_art(q) and contains(q,p1))
    grp="correct" if correct else ("wrong" if q["kind"]=="answerable" else q["kind"])
    rows.append(dict(i=qi,kind=q["kind"],group=grp,q=q["q"],cos1=float(CS[qi][p1]),cos3=float(max(CS[qi][p] for p,_ in fin)),
        z=float((CS[qi][p1]-c.mean())/c.std()),rrf=float(fin[0][1]),cov=cov,nscan=int(len(scan))))
json.dump(rows,open("cutoff_rows.json","w"),indent=1)
def auc(pos,neg):
    s=0
    for a in pos:
        for b in neg: s+= 1 if a>b else (.5 if a==b else 0)
    return s/(len(pos)*len(neg))
out=["| statistic | correct min/med/max | wrong-passage | off-topic | near-miss | AUC all | AUC vs near-miss | threshold (> t) | correct kept |","|---|---|---|---|---|---|---|---|---|"]
G=lambda g,k:[r[k] for r in rows if r.get("group")==g]
for k,lab in (("cos1","top1 cosine"),("cos3","max cosine of top3"),("z","z of top1 cosine"),("rrf","top1 RRF"),("cov","term coverage")):
    pos=G("correct",k); neg=[r[k] for r in rows if r.get("group") in("wrong","offtopic","nearmiss")]
    un=G("offtopic",k)+G("nearmiss",k); t=max(un); kept=sum(1 for x in pos if x>t)
    f=lambda v:"%.3f/%.3f/%.3f"%(min(v),statistics.median(v),max(v)) if v else "-"
    out.append(f"| {lab} | {f(pos)} | {f(G('wrong',k))} | {f(G('offtopic',k))} | {f(G('nearmiss',k))} | {auc(pos,neg):.3f} | {auc(pos,G('nearmiss',k)):.3f} | {t:.3f} | {kept}/{len(pos)} |")
out.append(f"counts: correct={len(G('correct','cos1'))} wrong={len(G('wrong','cos1'))} off={len(G('offtopic','cos1'))} near={len(G('nearmiss','cos1'))}")
open("table3.md","w").write("\n".join(out)); print("\n".join(out))
