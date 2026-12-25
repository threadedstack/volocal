import json, subprocess, sys, os, numpy as np, time
SEP="<#sep#>"
def embed_file(gguf, texts, ngl="0", extra=()):
    fn = f"/tmp/_x_{os.getpid()}.txt"
    fn = os.path.join(os.path.dirname(os.path.abspath(__file__)), f"_in_{os.getpid()}.txt")
    open(fn,"w").write(SEP.join(t.replace("\n"," ") for t in texts))
    r = subprocess.run(["llama-embedding","-m",GG,"--pooling","cls","--embd-normalize","2","--embd-output-format","array","--embd-separator",SEP,"-f",fn,"-ngl",ngl,*extra],capture_output=True,text=True)
    os.remove(fn)
    out=r.stdout
    if "[[" not in out: raise RuntimeError(r.stderr[-1500:])
    return np.array(json.loads(out[out.index("[["):]),dtype=np.float32)
GG=os.path.join(os.path.dirname(os.path.abspath(__file__)),"bge.gguf")
if __name__=="__main__":
    arts=json.load(open("articles.json"))
    ps=[p for a in arts for p in a["passages"]][:600]
    for ngl,th in (("0",None),("0","4"),("99",None)):
        t=time.time(); e=embed_file(GG,ps,ngl,("-t",th) if th else ()); dt=time.time()-t
        print(ngl,th,e.shape,dt,len(ps)/dt, np.linalg.norm(e[0]))
