import json, sys, numpy as np
S=sys.argv[1]
E=np.load(S+"/pass_vec.npy"); QV=np.load(S+"/q_vec.npy"); R=json.load(open(S+"/cutoff_rows.json"))
arts=json.load(open(S+"/articles.json")); ART=np.array([i for i,a in enumerate(arts) for _ in a["passages"]])
hubvec=E.mean(0); HUB=E@hubvec
def gate(cos,hub):
    n=len(cos); hq=cos.mean(); s=2*cos-hq-hub; m=s.mean(); sd=s.std()
    ab=np.sort(s[s>m])[::-1]
    if len(ab)<2 or sd==0: return None,0
    drops=ab[:-1]-ab[1:]; at=int(drops.argmax())
    return float((ab[0]-ab[at+1])/sd), at+1
def auc(pos,neg):
    return sum((p>n)+0.5*(p==n) for p in pos for n in neg)/(len(pos)*len(neg))
for name,mode in (("gap over every passage","all"),("gap over the passages of the 10 closest articles","art")):
    G={}
    for r in R:
        q=QV[r["i"]]; cos=E@q
        if mode=="all": g,k=gate(cos,HUB)
        else:
            VB=np.stack([E[ART==i].mean(0) for i in range(len(arts))]) if "VB" not in globals() else globals()["VB"]
            globals()["VB"]=VB
            top=np.argsort(-(VB/np.linalg.norm(VB,axis=1,keepdims=True))@q)[:10]
            m=np.isin(ART,top); g,k=gate(cos[m],HUB[m])
        G.setdefault(r["group"],[]).append(g if g is not None else -9)
    print(name)
    for k,v in G.items(): print("  %-10s n=%2d min %.2f med %.2f max %.2f"%(k,len(v),min(v),float(np.median(v)),max(v)))
    ks=list(G); pos=G[ks[0]]
    neg=[x for k in ks if k not in (ks[0],) and k!="wrong" for x in G[k]]
    print("  groups:",ks," AUC correct vs unanswerable: %.3f"%auc(G["correct"],neg))
    hi=max(neg); print("  cut above every unanswerable keeps %d of %d correct"%(sum(x>hi for x in G["correct"]),len(G["correct"])))
    for k in ks:
        if k not in("correct","wrong"): hi=max(G[k]); print("  cut above every %s keeps %d of %d correct"%(k,sum(x>hi for x in G["correct"]),len(G["correct"])))
