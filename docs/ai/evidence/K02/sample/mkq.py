import json,re,sys
sys.path.insert(0,"/private/tmp/claude-501/-Users-lancetipton-keg-hub-external-apps-volocal/ec7af434-c569-4d9c-bba0-8ac2b142b07b/scratchpad/packs")
import measure as m
A={a["title"]:a for a in json.load(open("articles.json"))}
# (style, query, title, answer, region)
ans=[
# body, second half of long articles
("N","On what date did Melville write the earliest surviving letter that mentions the whale book?","Moby-Dick","May 1, 1850","body"),
("K","Zhou Enlai arrival Chongqing date","Zhou Enlai","December 1938","body"),
("N","What did Zhou Enlai injure when he fell off a horse in Yan'an?","Zhou Enlai","right elbow","body"),
("K","Wuthering Heights British poll love story year","Wuthering Heights","2007","body"),
("N","When was the pedestrian Iron Bridge across the Main in Frankfurt built?","Frankfurt","1868","body"),
("K","Little Richard 2019 Tennessee arts award","Little Richard","Distinguished Artist Award","body"),
("N","How big is Lough Neagh?","Northern Ireland","151 square miles","body"),
("K","Northern Ireland tourists 2019 visitors","Northern Ireland","5.3m","body"),
("N","How much was the Premier League's third television deal with BSkyB worth?","Premier League","£1.024 billion","body"),
("K","Imperial Rule Assistance Association founder prime minister","Empire of Japan","Fumimaro Konoe","body"),
("N","Who carried out the first corneal transplant?","Transplantation (medicine)","Eduard Zirm","body"),
("K","maximum depth Trimix diver certification","Underwater diving","100 metres","body"),
("N","When were the first lymphoma patients given the mustard drug intravenously?","Chemotherapy","December 1942","body"),
("K","Freud Beyond the Pleasure Principle publication year","Sigmund Freud","1920","body"),
("N","Which institute developed paper batteries from carbon nanotubes?","Carbon nanotube","Rensselaer Polytechnic Institute","body"),
# body, other
("K","Bangkok population 2010 census","Bangkok","8,305,218","body"),
("N","How fast can a giraffe sprint?","Giraffe","60 km/h","body"),
("K","tallest building Ottawa","Ottawa","Claridge Icon","body"),
("N","How long do wild female orcas live?","Orca","50 to 80 years","body"),
("K","eurozone population millions of people","Euro","347 million","body"),
# intro
("N","Who is the volt unit named after?","Volt","Alessandro Volta","intro"),
("K","cerium atomic number","Cerium","58","intro"),
("N","Who directed the film Sholay?","Sholay","Ramesh Sippy","intro"),
("K","Ishiguro Nobel Prize year","Kazuo Ishiguro","2017","intro"),
("N","How long is the Strait of Malacca?","Strait of Malacca","900 kilometres","intro"),
("K","Ada Lovelace birth date","Ada Lovelace","10 December 1815","intro"),
("N","How long is the Orinoco River?","Orinoco","2,140 km","intro"),
("K","Latynina Olympic gold medals record","Larisa Latynina","nine","intro"),
("N","Who shared the 1973 Nobel Prize with Konrad Lorenz?","Konrad Lorenz","Nikolaas Tinbergen","intro"),
("K","Trans-Siberian Railway length","Trans-Siberian Railway","9,289 kilometers","intro"),
("N","Which novel won Edith Wharton the Pulitzer Prize?","Edith Wharton","The Age of Innocence","intro"),
("K","Battleship Potemkin director","Battleship Potemkin","Sergei Eisenstein","intro"),
("N","Which Siberian city is bigger than Omsk?","Omsk","Novosibirsk","intro"),
("K","Brahmaputra source lake Tibet","Brahmaputra River","Manasarovar Lake","intro"),
("N","Which countries meet at Lake Chad?","Lake Chad","Cameroon","intro"),
("K","Sea of Azov Black Sea strait connection","Sea of Azov","Strait of Kerch","intro"),
("N","What is another name for kohlrabi?","Kohlrabi","German turnip","intro"),
("K","Monet death date","Claude Monet","5 December 1926","intro"),
("N","What is the capital city on Luzon?","Luzon","Manila","intro"),
("K","snapping turtle scientific name","Common snapping turtle","Chelydra serpentina","intro"),
]
off=["How do I feed a sourdough starter?","What is the treatment for tonsillitis?","Who painted Guernica?","Who wrote The Great Gatsby?","How long do kangaroo joeys stay in the pouch?","How do you do an ollie on a skateboard?","What is the price of bitcoin?","How do I make lasagna from scratch?","How do you play the bagpipes?","How do I solve a cryptic crossword?"]
near=[("How much did Battleship Potemkin cost to make?","Battleship Potemkin"),("trans-siberian ticket price","Trans-Siberian Railway"),("How tall is Larisa Latynina?","Larisa Latynina"),("cerium boiling point","Cerium"),("In what year was Alessandro Volta born?","Volt"),("How many copies have Kazuo Ishiguro's books sold?","Kazuo Ishiguro"),("What is the water temperature of the Orinoco?","Orinoco"),("Edith Wharton net worth","Edith Wharton"),("How much does cerium cost per kilogram?","Cerium"),("How much did Moby-Dick cost to print in 1851?","Moby-Dick")]
out=[]
for s,q,t,a,r in ans:
    a_=A[t]; ps=a_["passages"]
    idx=[i for i,p in enumerate(ps) if a in p]
    intro=a_["intro"]
    ni=len(m.passages(intro)); ipass=[i for i in idx if i<ni]
    assert idx, (t,a)
    if r=="intro": assert ipass,(t,a)
    else: assert not ipass and idx,(t,a)
    second=[i for i in idx if i>=len(ps)/2]
    out.append(dict(kind="answerable",style=s,q=q,title=t,answer=a,region=r,answer_passages=idx,n_passages=len(ps),second_half=bool(second and len(ps)>=200)))
for q in off: out.append(dict(kind="offtopic",q=q))
for q,t in near: out.append(dict(kind="nearmiss",q=q,title=t))
json.dump(out,open("questions.json","w"),indent=1,ensure_ascii=False)
print(len(out),sum(o.get("second_half",False) for o in out))
print([ (o["title"],o["answer_passages"]) for o in out if o["kind"]=="answerable" and o["region"]=="body"])
