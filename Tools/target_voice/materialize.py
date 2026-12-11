"""Materialize disposable review meetings; no writes to the supplied source library.
Build one unnamed, editable speaker per confirmed non-owner group. Attribute
existing words only, preserving undecided words and the remote transcript.
"""
from pathlib import Path
from collections import Counter
import argparse,json,uuid

def read(f):return json.loads(f.read_text())
def key(w):return (w['range']['start'],w['range']['end'],w['text'])
def joined(words):
    out=''
    for w in words:
        x=w['text'].strip()
        if out and x and (w['text'][:1].isspace() or out[-1].isascii() and out[-1].isalnum() and x[0].isascii() and x[0].isalnum()):out+=' '
        out+=x
    return out

def materialize(source,out,by_group):
    m=read(source);trans=m['transcription'];words=lambda t: [w.get('word',w) for w in next(iter(t['content'].values()))['_0']];mic={key(w) for w in words(trans['me'])}-{key(w) for w in words(trans['remote'])}
    room=m.get('separatedTrack')=='me';field='remoteSegments' if room else 'micSegments';turns=m.get(field) or [];mic_ids={'me'}|{t['speaker'] for t in turns}; visible=m['utterances'];bg=m['backgroundUtterances'];owners={key(w):(u['speaker'],is_bg) for rows,is_bg in [(visible,False),(bg,True)] for u in rows if u['speaker'] in mic_ids for w in u['words'] if key(w) in mic}
    # A word on both tracks, or duplicate identical occurrences on the mic,
    # lacks a unique address: keep its original assignment.
    duplicates = {k for k,n in Counter(key(w) for w in words(trans['me'])).items() if n > 1}
    mic.difference_update(duplicates)
    owners = {k:v for k,v in owners.items() if k in mic}
    ids=[s['id'] for s in m['speakers']+m['backgroundSpeakers']];next_id=max([0]+[int(x[1:]) for x in ids if x.startswith('r') and x[1:].isdigit()])+1
    moves={};new_ids=[]
    for group in by_group:
        decisions={key(r['word']):r['owner'] for r in group}; current=None;last_end=None
        for word in words(trans['me']):
            k=key(word);old=owners.get(k);decision=decisions.get(k)
            if old is not None and decision is False and (old[0]=='me' or old[1]):
                if current is None or k[0]-last_end>1.5:
                    current='r'+str(next_id);next_id+=1;new_ids.append(current)
                    m['speakers'].append(dict(id=current,label='其他人聲 '+str(len(new_ids)),embeddings=[]))
                moves[k]=current;last_end=k[1]
            else:
                current=None
                if old is not None and decision is True and old[0]!='me':moves[k]='me'
    # Split at the proposed words' true time boundaries. Never extend an
    # inferred turn into neighbouring speech; verify deletion with the app API.
    for (a,b,_),speaker in moves.items():
        remaining=[]
        for t in turns:
            s,e=t['range']['start'],t['range']['end']
            if min(e,b)<=max(s,a):remaining.append(t);continue
            if s<a:remaining.append(dict(t,range=dict(start=s,end=a)))
            if b<e:remaining.append(dict(t,range=dict(start=b,end=e)))
        remaining.append(dict(speaker=speaker,range=dict(start=a,end=b),requiresOverlap=True));turns=remaining
    if moves:m[field]=sorted(turns,key=lambda t:t['range']['start'])
    fgout=[];bgout=[];counter=0;used={u['id'] for u in visible+bg}
    for arr,was_bg in [(visible,False),(bg,True)]:
        for u in arr:
            if u['speaker'] not in mic_ids or not any(key(w) in moves for w in u['words']):
                (bgout if was_bg else fgout).append(u);continue
            groups=[]
            for w in u['words']:
                k=key(w);dest=moves.get(k,u['speaker']);background=was_bg and k not in moves
                if not groups or groups[-1][:2]!=(dest,background):groups.append((dest,background,[]))
                groups[-1][2].append(w)
            for i,(speaker,background,ww) in enumerate(groups):
                counter+=1;ident=u['id'] if i==0 else 'review-'+str(counter)
                assert i==0 or ident not in used
                row=dict(u,id=ident,speaker=speaker,range=dict(start=ww[0]['range']['start'],end=max(w['range']['end'] for w in ww)),words=ww,text=joined(ww));(bgout if background else fgout).append(row)
    m['utterances']=sorted(fgout,key=lambda u:u['range']['start']);m['backgroundUtterances']=sorted(bgout,key=lambda u:u['range']['start']);
    if moves:m['outputs']['isStale']=True;m['suggestions']['isStale']=True
    assert Counter(key(w) for u in visible+bg for w in u['words'])==Counter(key(w) for u in fgout+bgout for w in u['words'])
    assert str(uuid.UUID(m['id'])).upper() == m['id'].upper()
    dest=out/m['id'];dest.mkdir(parents=True,exist_ok=False);(dest/'meeting.json').write_text(json.dumps(m,ensure_ascii=False));return dict(id=m['id'],speakers=new_ids,changes=len(moves))

if __name__=='__main__':
    p=argparse.ArgumentParser();p.add_argument('library',type=Path);p.add_argument('proposals',type=Path);p.add_argument('output',type=Path);p.add_argument('--single-meeting');a=p.parse_args();assert a.output.resolve()!=a.library.resolve();d=read(a.proposals);assert not a.output.exists();a.output.mkdir(parents=True);rows=[]
    if a.single_meeting: assert str(uuid.UUID(a.single_meeting)).upper()==a.single_meeting.upper()
    for ident in d:
        if not a.single_meeting: assert str(uuid.UUID(ident)).upper()==ident.upper()
    if a.single_meeting:rows.append(materialize(a.library/a.single_meeting/'meeting.json',a.output,list(d.values())))
    else:
        for id,assign in d.items():rows.append(materialize(a.library/id/'meeting.json',a.output,[assign]))
    (a.output/'delete-cases.json').write_text(json.dumps(rows,indent=2));print('meetings',len(rows),'with deletable speakers',sum(bool(r['speakers']) for r in rows),'moved words',sum(r['changes'] for r in rows))
