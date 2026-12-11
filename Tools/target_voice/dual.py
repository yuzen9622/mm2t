"""Two explicit enrollment references -> complementary time-frequency masks.
The competing reference is mined from pre-existing mic turns, never from the
labelled clean test sources. An anchor inside the tile cannot score itself.
"""
from pathlib import Path
import importlib.util,json,sys
import numpy as np
from scipy.signal import resample_poly,stft,istft
from scipy.ndimage import uniform_filter1d
import torch
spec=importlib.util.spec_from_file_location('beam',Path(__file__).with_name('speakerbeam.py'));beam=importlib.util.module_from_spec(spec);spec.loader.exec_module(beam);io=beam.io

def inner(x,y):return float(np.dot(x,y)) if x is not None and y is not None else -1.
def band(x):return resample_poly(resample_poly(x,1,2),2,1)[:len(x)].astype(np.float32)
def candidates(m,x,ver,refs):
    turns=(m['remoteSegments'] if m.get('separatedTrack')=='me' else m.get('micSegments')) or [];result=[]
    for t in turns:
        a,b=t['range']['start'],t['range']['end'];b=min(b,a+8.)
        if t['speaker']=='me' or b-a<1.:continue
        if any(o['speaker']!=t['speaker'] and max(a,o['range']['start'])<min(b,o['range']['end']) for o in turns):continue
        clip=x[round(a*16000):round(b*16000)];vec=ver.vector(clip)
        if vec is None or max(inner(vec,r) for r in refs)>=.36:continue
        result.append((a,b,clip))
    return result

def extract(net,x,c):
    n=max(1,len(x));env=np.sqrt(np.maximum(1e-10,uniform_filter1d((x*x).astype(np.float64),min(n,4000))))
    gain=np.clip((.04/np.maximum(env,.0005))**.7,.5,12.).astype(np.float32)
    return net.extract(x*gain,c)/gain

def run(root,subset,weights,model,library):
    torch.set_num_threads(2);torch.set_num_interop_threads(1);net=beam.SpeakerBeam(weights);ver=io.Verify(library,model)
    jobs=json.loads((root/('real-beam-jobs.json' if subset=='real' else 'bench-jobs.json')).read_text());out=root/(subset+'-dual');out.mkdir(exist_ok=True);manifest=[]
    for j in jobs:
        d=out/j['id'];d.mkdir(exist_ok=True);x=io.load_wave(j['wav']);m=json.loads((Path(j['meeting']) if 'meeting' in j else root/'baseline'/j['id']/'meeting.json').read_text());refs=ver.references(j)
        if not refs:
            manifest.append(dict(id=j['id'],windows=[]));(out/'streams.json').write_text(json.dumps(manifest,indent=2));continue
        try:owner=beam.reference(j,ver,refs)
        except ValueError:
            manifest.append(dict(id=j['id'],windows=[]));(out/'streams.json').write_text(json.dumps(manifest,indent=2));continue
        own_ctx=net.condition(owner);ref0=ver.vector(band(owner));pool=candidates(m,x,ver,refs);start=j.get('offset',0);end=j.get('end',len(x)/16000);windows=[]
        for tile in range(round(start*16000),round(end*16000),16*16000):
            a=tile/16000;b=min(end,a+16.);lo=max(start,a-1);hi=min(end,b+1);part=x[round(lo*16000):round(hi*16000)];path=[d/f'{tile}-{k}.wav' for k in range(2)];w=dict(start=a,end=b,offset=lo,paths=list(map(str,path)),owner=None,scores=[])
            if pool:
                # Prefer an external reference near this tile, then one from its edge.
                s,e,other=min(pool,key=lambda v:(max(0,min(b,v[1])-max(a,v[0]))>0,max(0,max(a-v[1],v[0]-b)), -min(v[1]-v[0],4.)))
                ref1=ver.vector(band(other));other_ctx=net.condition(other);y0=extract(net,part,own_ctx);y1=extract(net,part,other_ctx);mix=band(part)
                def spec(x):return stft(x,fs=16000,nperseg=512,noverlap=384)[2]
                z=spec(mix);power=lambda v:np.abs(spec(v))**2;p0,p1=power(y0),power(y1);mask=p0/(p0+p1+1e-12)
                sep=[istft(z*h,fs=16000,nperseg=512,noverlap=384)[1][:len(mix)] for h in [mask,1-mask]]
                vec=[ver.vector(v) for v in sep];comp=[[inner(v,u) for u in (ref0,ref1)] for v in vec];w['scores']=comp;w['exclude']=[s,e]
                if comp[0][0]>=.62 and comp[0][1]<.36 and comp[1][0]<.36 and comp[1][1]>=.36 and comp[1][1]>comp[1][0]:w['owner']=0
                for p,v in zip(path,sep):
                    io.save(p,beam.asr.for_asr(v))
                    io.save(p.with_suffix('.linear.wav'),v)
            windows.append(w)
        manifest.append(dict(id=j['id'],windows=windows));(out/'streams.json').write_text(json.dumps(manifest,indent=2));print(j['id'],[(w['owner'],w['scores']) for w in windows],flush=True)
    ver.lib.mm2t_speaker_destroy(ver.handle)
if __name__=='__main__':
    with torch.inference_mode():run(Path(sys.argv[1]),sys.argv[2],Path(sys.argv[3]),Path(sys.argv[4]),Path(sys.argv[5]))
