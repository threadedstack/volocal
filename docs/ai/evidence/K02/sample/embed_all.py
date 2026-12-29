import json, time, numpy as np, sys
from multiprocessing.pool import ThreadPool
import emb
arts=json.load(open("articles.json"))
ps=[p for a in arts for p in a["passages"]]
CH=2500; chunks=[ps[i:i+CH] for i in range(0,len(ps),CH)]
NP=int(sys.argv[1])
t=time.time()
res=[]
for ci,c in enumerate(chunks):
    res.append(emb.embed_file(emb.GG,c)); print(ci,len(chunks),time.time()-t,flush=True)
dt=time.time()-t
E=np.vstack(res); np.save("pass_vec.npy",E)
json.dump(dict(n=len(ps),sec=dt,per_sec=len(ps)/dt,procs=NP,ngl=0),open("emb_throughput.json","w"))
print(E.shape,dt,len(ps)/dt)
