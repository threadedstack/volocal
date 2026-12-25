import json,sys,re
A={a["title"]:a for a in json.load(open("articles.json"))}
def show(title, lo=0.0, hi=1.0, pat=None, n=8, w=330):
    ps=A[title]["passages"]; L=len(ps); c=0
    for i,p in enumerate(ps):
        if i<lo*L or i>=hi*L: continue
        if pat and not re.search(pat,p): continue
        print(f"[{title}#{i}/{L}] {p[:w]}"); c+=1
        if c>=n: break
if __name__=="__main__":
    t=sys.argv[1]; lo=float(sys.argv[2]); hi=float(sys.argv[3]); pat=sys.argv[4] if len(sys.argv)>4 else None
    n=int(sys.argv[5]) if len(sys.argv)>5 else 8
    show(t,lo,hi,pat,n)
