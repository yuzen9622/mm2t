"""Prepare ASR-only copies. Preserve microphone mixture consistency instead of discarding quiet residual speech."""
import json,sys,wave
from pathlib import Path
import numpy as np
from scipy.signal import resample_poly

def read(p):return json.loads(p.read_text())
def pcm(p):
    with wave.open(str(p)) as f:
        assert f.getnchannels()==1 and f.getframerate()==16000
        return np.frombuffer(f.readframes(f.getnframes()),'<i2').astype(np.float32)/32768

def write(p,x):
    with wave.open(str(p),'wb') as f:
        f.setparams((1,2,16000,0,'NONE','not compressed'));f.writeframes(np.rint(np.clip(x,-1,32767/32768)*32768).astype('<i2').tobytes())

def for_asr(x):
    # Gain for transcription only. A compressor prevents one transient from forcing every other frame below VAD.
    rms=float(np.mean(x*x)**0.5); gain=min(10**(24/20),.07/max(rms,1e-9))
    return .95*np.tanh(x*gain/.95)

def prepare(root,subset):
    jobs={r['id']:r for r in read(root/(subset+'-jobs.json'))};manifest=read(root/subset/'streams.json');out=root/(subset+'-residual');out.mkdir(exist_ok=True)
    for row in manifest:
        job=jobs[row['id']];x=pcm(job['wav']);d=out/row['id'];d.mkdir(exist_ok=True)
        for i,w in enumerate(row['windows']):
            if w['owner'] is None:continue
            owner=w['owner'];estimated=pcm(w['paths'][owner]);start=round(w['offset']*16000);mix=resample_poly(resample_poly(x[start:start+len(estimated)],1,2),2,1)[:len(estimated)]
            scale=np.dot(estimated,mix)/max(np.dot(estimated,estimated),1e-10); own=estimated*scale; other=mix-own
            paths=[d/f'{i}-{j}.wav' for j in range(2)];write(paths[owner],for_asr(own));write(paths[1-owner],for_asr(other));w['paths']=list(map(str,paths));w['residual_scale']=float(scale)
    (out/'streams.json').write_text(json.dumps(manifest,indent=2))

if __name__=='__main__':prepare(Path(sys.argv[1]),sys.argv[2])
