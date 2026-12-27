"""Offline Conv-TasNet + enrolled ERes2NetV2 verification. Never reads word labels.

Inputs in jobs.json: id, wav, offset, end and either enrollment WAV or local
prints JSON. Outputs: two anonymous time-aligned waveforms per tile plus the
index of the verified owner, or null when identity is ambiguous.
"""
import argparse, ctypes, hashlib, importlib.util, json, wave
from pathlib import Path
import numpy as np
from scipy.signal import resample_poly
import torch


def load_wave(p, a=0, b=None):
    with wave.open(str(p)) as f:
        assert (f.getframerate(), f.getsampwidth(), f.getnchannels()) == (16000, 2, 1)
        start = int(round(16000*a)); end = f.getnframes() if b is None else min(f.getnframes(), int(round(16000*b)))
        f.setpos(start)
        return np.frombuffer(f.readframes(end-start), '<i2').astype(np.float32)/32768


def save(p, x):
    with wave.open(str(p), 'wb') as f:
        f.setparams((1,2,16000,0,'NONE','not compressed'))
        f.writeframes(np.rint(np.clip(x, -1, 32767/32768)*32768).astype('<i2').tobytes())


class Verify:
    def __init__(self, library, model):
        self.lib = ctypes.CDLL(str(library)); P=ctypes.POINTER(ctypes.c_float)
        self.lib.mm2t_speaker_create.argtypes=[ctypes.c_char_p]; self.lib.mm2t_speaker_create.restype=ctypes.c_void_p
        self.lib.mm2t_speaker_embed.argtypes=[ctypes.c_void_p,P,ctypes.c_int32,P]; self.lib.mm2t_speaker_destroy.argtypes=[ctypes.c_void_p]
        self.handle=self.lib.mm2t_speaker_create(bytes(model)); assert self.handle

    def vector(self, x):
        # Don't infer a print from silence. Join only active 20 ms frames, in
        # time order; no source annotations or transcripts are involved.
        frames=x[:len(x)//320*320].reshape(-1,320); power=np.mean(frames*frames,axis=1)
        if not len(power): return None
        active=frames[power > max(np.percentile(power,95)*.01, 1e-8)].reshape(-1)
        if len(active)<16000: return None
        sig=np.ascontiguousarray(active[:128000],dtype=np.float32); out=np.zeros(192,np.float32); P=ctypes.POINTER(ctypes.c_float)
        if not self.lib.mm2t_speaker_embed(self.handle,sig.ctypes.data_as(P),len(sig),out.ctypes.data_as(P)):return None
        n=np.linalg.norm(out); return out/n if np.isfinite(n) and n>0 else None

    def references(self, job):
        if 'prints' in job:
            return [np.array(e['values'])/np.linalg.norm(e['values']) for p in json.loads(Path(job['prints']).read_text()) if p.get('isUser') for e in p['embeddings'] if e.get('modelID')=='3dspeaker-eres2netv2-zh-cn-16k-common-eda0bf86' and len(e['values'])==192]
        v=self.vector(load_wave(job['enrollment']));return [] if v is None else [v]


def run(args):
    torch.set_num_threads(2);torch.set_num_interop_threads(1)
    if hashlib.sha256(args.weights.read_bytes()).hexdigest() != 'ddf97d8341f616c6d8d1a4b20dd51042760392c6543e9eaac276c9f96eba0f0e':
        raise ValueError('Unexpected Conv-TasNet checkpoint')
    if hashlib.sha256(args.architecture.read_bytes()).hexdigest() != 'bfe0c8fc48fd1420416d21fe4a9921dedceaf2b90185b40d03e5a9e7651fdf61': raise ValueError('Unexpected torchaudio architecture source')
    spec=importlib.util.spec_from_file_location('reviewed_conv_tasnet',args.architecture);module=importlib.util.module_from_spec(spec);spec.loader.exec_module(module)
    net=module.conv_tasnet_base();net.load_state_dict(torch.load(args.weights,map_location='cpu',weights_only=True),strict=True);net.eval()
    verifier=Verify(args.library,args.model); manifest=[]
    for job in json.loads(args.jobs.read_text()):
        out=args.output/job['id'];out.mkdir(parents=True,exist_ok=True);refs=verifier.references(job)
        signal=load_wave(job['wav'],job.get('offset',0),job.get('end')); windows=[]
        for i in range(0,len(signal),16*16000):
            lo=max(0,i-16000);hi=min(len(signal),i+17*16000);part=signal[lo:hi];mono=resample_poly(part,1,2).astype(np.float32)
            with torch.inference_mode(): sep=net(torch.from_numpy(mono)[None,None,:])[0].cpu().numpy()
            waves=[resample_poly(y,2,1)[:len(part)].astype(np.float32) for y in sep];scores=[];paths=[]
            # Same gain for both stems. Normalising each independently would make separated silence audible.
            gain=min(1, .97/max(1e-9,max(np.max(np.abs(x)) for x in waves)))
            for j,x in enumerate(waves):
                v=verifier.vector(x);scores.append(None if v is None or not refs else float(max(np.dot(v,e) for e in refs)))
                path=out/f'{i}-{j}.wav';save(path,x*gain);paths.append(str(path))
            eligible=[j for j,s in enumerate(scores) if s is not None and s>=.62]
            owner=eligible[0] if len(eligible)==1 else None
            base=job.get('offset',0); windows.append(dict(offset=base+lo/16000,start=base+i/16000,end=base+min(len(signal),i+16*16000)/16000,paths=paths,scores=scores,owner=owner))
        manifest.append(dict(id=job['id'],windows=windows));(args.output/'streams.json').write_text(json.dumps(manifest,indent=2));print(job['id'],[(w['owner'],[None if s is None else round(s,2) for s in w['scores']]) for w in windows],flush=True)
    verifier.lib.mm2t_speaker_destroy(verifier.handle)


if __name__=='__main__':
    parser=argparse.ArgumentParser(description=__doc__)
    for arg in ('jobs','output','architecture','weights','library','model'):parser.add_argument('--'+arg,type=Path,required=True)
    run(parser.parse_args())
