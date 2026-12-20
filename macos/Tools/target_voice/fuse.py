"""Abstain on disagreements. A residual-lexical vote isn't sufficient when the
actual separated source for that word isn't acoustically dominant."""
from pathlib import Path
import importlib.util,json,sys,numpy as np
spec=importlib.util.spec_from_file_location('evidence',Path(__file__).with_name('evidence.py'));ev=importlib.util.module_from_spec(spec);spec.loader.exec_module(ev)

def run(root,subset,peer_check=None):
    rd=ev.read;key=ev.key;st=rd(root/subset/'streams.json');lex=rd(root/(subset+'-residual')/'proposals.json');dual=rd(root/(subset+'-distinct')/'waveform-proposals.json');out={}
    for row in st:
        ident=row['id'];votes={key(r['word']):r for r in dual[ident]};contradicted=set()
        for w in row['windows']:
            if w['owner'] is None:continue
            y=np.stack([ev.pcm(w['paths'][w['owner']]),ev.pcm(w['paths'][1-w['owner']])]);
            for r in lex[ident]:
                # Blind two-source networks also split solo speech. Require independent
                # same-meeting evidence of the second voice before taking words from me.
                if not r['owner'] and peer_check is not None and not peer_check.get((ident,w['start']),False):continue
                a,b,_=key(r['word']);center=(a+b)/2
                if not w['start']<=center<w['end']:continue
                db=ev.dominance(y,min(a,center-.08)-w['offset'],max(b,center+.08)-w['offset'])
                if db is None or ((db if r['owner'] else -db)>6).mean()<.9:continue
                k=key(r['word']);prev=votes.get(k)
                if prev and prev['owner']!=r['owner']:contradicted.add(k)
                else:votes[k]=r
        out[ident]=[r for k,r in sorted(votes.items(),key=lambda kv:kv[0][0]) if k not in contradicted]
    (root/(subset+('-review.json' if peer_check is not None else '-fusion.json'))).write_text(json.dumps(out,ensure_ascii=False))
if __name__=='__main__':run(Path(sys.argv[1]),sys.argv[2])
