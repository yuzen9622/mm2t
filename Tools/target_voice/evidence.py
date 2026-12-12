"""Fuse independent text evidence with time-local support in the separated waveforms.
For two positively anchored sources only, also propose a complete punctuated
phrase when one estimate dominates throughout it. Decisions are review-only.
No speaker labels from the controlled mixtures are used by the proposer.
"""
import json,sys,wave
from pathlib import Path
import numpy as np

def read(p):return json.loads(p.read_text())
def key(w):return (w['range']['start'],w['range']['end'],w['text'])
def pcm(p):
    with wave.open(str(p)) as f:return np.frombuffer(f.readframes(f.getnframes()),'<i2').astype(np.float64)/32768

def dominance(waves,a,b):
    # Leave short/point tokens alone; their duration does not support a reliable vote.
    a=max(0,round(a*16000));b=min(waves.shape[1],round(b*16000));n=(b-a)//320
    if n<3:return None
    y=waves[:,a:a+n*320].reshape(2,n,320);power=(y*y).mean(axis=2);energy=power.max(axis=0);active=energy>max(1e-8,np.percentile(energy,90)*.01)
    if not active.any():return None
    db=10*np.log10((power[0,active]+1e-12)/(power[1,active]+1e-12));return db

def vote(waves,phrase,offset,lex):
    out={};a=phrase[0]['range']['start'];b=phrase[-1]['range']['end'];db=dominance(waves,a-offset,b-offset)
    # Directly estimate two voices before requiring stable dominance of that source.
    # No majority-vote extension across a competing lexical match.
    if db is not None and b-a>=1 and len(db)>=20 and phrase[-1]['text'].endswith(tuple('。！？.!?')):
        for own in [True,False]:
            side=db if own else -db
            if (side>6).mean()>=.9 and all(lex.get(key(w),own)==own for w in phrase):
                out.update((key(w),own) for w in phrase);return out
    for w in phrase:
        k=key(w)
        if k not in lex:continue
        own=lex[k];center=(k[0]+k[1])/2;db=dominance(waves,min(k[0],center-.08)-offset,max(k[1],center+.08)-offset)
        if db is not None and ((db if own else -db)>0).mean()>=.75:out[k]=own
    return out

def run(root,kind):
    d=root/(kind+'-distinct');manifest=read(d/'streams.json');proposals=read(d/'proposals.json');result={}
    for row in manifest:
        id=row['id'];m=read((root/'baseline'/id if kind=='bench' else next((root/'realbase').glob('*/meeting.json')).parent)/'meeting.json');source=next(iter(m['transcription']['me']['content'].values()))['_0'];lex={key(p['word']):p['owner'] for p in proposals[id]};decisions={}
        for w in row['windows']:
            if w['owner'] is None:continue
            waves=np.stack([pcm(Path(f).with_suffix('.linear.wav')) for f in w['paths']]);p=[];ex=w.get('exclude',[-9999,-9999])
            for word in source:
                a,b,_=key(word)
                if not w['start']<=(a+b)/2<w['end'] or not (b<ex[0] or a>ex[1]):
                    if p:decisions.update(vote(waves,p,w['offset'],lex));p=[]
                    continue
                if p and a-p[-1]['range']['end']>.8:decisions.update(vote(waves,p,w['offset'],lex));p=[]
                p.append(word)
                if word['text'].endswith(tuple('。？！.!?')):decisions.update(vote(waves,p,w['offset'],lex));p=[]
            if p:decisions.update(vote(waves,p,w['offset'],lex))
        result[id]=[dict(word=word,owner=decisions[key(word)]) for word in source if key(word) in decisions]
    (d/'waveform-proposals.json').write_text(json.dumps(result,ensure_ascii=False))

if __name__=='__main__':run(Path(sys.argv[1]),sys.argv[2])
