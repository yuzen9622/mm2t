"""Local TD-SpeakerBeam experiment. Fixed ESPnet LibriMix CC-BY-4.0 checkpoint.
Unlike post-hoc speaker sorting, the enrollment auxiliary network conditions
mask estimation. Residual + extracted target reconstruct the band-limited mix.
"""
import argparse,hashlib,importlib.util,json
from pathlib import Path
import numpy as np
import torch
import torch.nn.functional as F
from scipy.signal import resample_poly

def sibling(name):
    spec=importlib.util.spec_from_file_location(name,Path(__file__).with_name(name+'.py'));m=importlib.util.module_from_spec(spec);spec.loader.exec_module(m);return m
io=sibling('extract');asr=sibling('residual')

class SpeakerBeam:
    def __init__(self, checkpoint):
        if hashlib.sha256(checkpoint.read_bytes()).hexdigest() != '7e1d6831d0df187ae8b23ed4d6804d07d0ec314336266e99f7da41a2f8ad055f':
            raise ValueError('Unexpected TD-SpeakerBeam checkpoint')
        self.w=torch.load(checkpoint,weights_only=True,map_location='cpu');self.used=set()
    def weight(self,k):self.used.add(k);return self.w[k]
    def conv(self,x,k,**kwargs):return F.conv1d(x,self.weight(k+'.weight'),**kwargs)
    def prelu(self,x,k):return F.prelu(x,self.weight(k+'.weight'))
    def norm(self,x,k,dims):
        var,mean=torch.var_mean(x,dim=dims,keepdim=True,unbiased=False)
        return (x-mean)*torch.rsqrt(var+torch.finfo(x.dtype).eps)*self.weight(k+'.gamma')+self.weight(k+'.beta')
    def net(self,feat,which,conditioning=None):
        prefix='extractor.'+which+'.network.';x=self.conv(self.norm(feat,prefix+'0',(1,)),prefix+'1');skip=0
        for stack in range(1 if conditioning is None else 4):
            for repeat in range(8):
                k=prefix+f'2.{stack}.{repeat}.net.';d=1<<repeat
                h=self.norm(self.prelu(self.conv(x,k+'0'),k+'1'),k+'2',(1,2))
                h=self.conv(h,k+'3.net.0',groups=h.shape[1],dilation=d,padding=d)
                h=self.norm(self.prelu(h,k+'3.net.1'),k+'3.net.2',(1,2));res=self.conv(h,k+'3.net.3');inc=self.conv(h,k+'3.skip_conv')
                if conditioning is not None and stack==0 and repeat==7:
                    a,b=conditioning.chunk(2,dim=1);res=res*a;inc=inc*b
                x=x+res;skip=skip+inc
        z=self.conv(self.prelu(skip,prefix+'3'),prefix+'4');return z if conditioning is None else F.relu(z)
    def encode(self,wav):return F.relu(self.conv(torch.from_numpy(resample_poly(wav,1,2).astype(np.float32))[None,None,:],'encoder.conv1d',stride=16))
    def condition(self,ref):return self.net(self.encode(ref),'auxiliary_net').mean(-1,keepdim=True)
    def extract(self,wav,conditioning):
        feat=self.encode(wav);mask=self.net(feat,'tcn',conditioning);n=(len(wav)+1)//2
        out=F.conv_transpose1d(feat*mask,self.weight('decoder.convtrans1d.weight'),stride=16,output_padding=(n-32)%16)[0,0]
        assert self.used==set(self.w) and out.numel()==n and torch.isfinite(out).all()
        return resample_poly(out.numpy(),2,1)[:len(wav)]

def reference(job,verifier,refs):
    if 'enrollment' in job:return io.load_wave(job['enrollment'])[:128000]
    m=json.loads(Path(job['meeting']).read_text());choices=[]
    for turn in m.get('micSegments') or []:
        a,b=turn['range']['start'],turn['range']['end']
        if turn['speaker']!='me' or b-a<1.5 or any(max(a,s)<min(b,e) for s,e in job['excluded']):continue
        clip=io.load_wave(job['wav'],a,b);v=verifier.vector(clip)
        if v is None:continue
        score=max(np.dot(v,e) for e in refs)
        if score>=.70:choices.append((score,clip))
    if not choices:raise ValueError('No independently verified enrollment sample')
    return np.concatenate([x for _,x in sorted(choices,key=lambda it:-it[0])[:3]])[:128000]

def run(args):
    torch.set_num_threads(2);torch.set_num_interop_threads(1);net=SpeakerBeam(args.weights);v=io.Verify(args.library,args.model);rows=[]
    for job in json.loads(args.jobs.read_text()):
        dest=args.output/job['id'];dest.mkdir(parents=True,exist_ok=True);refs=v.references(job);ctx=net.condition(reference(job,v,refs));base=job.get('offset',0);wav=io.load_wave(job['wav'],base,job.get('end'));windows=[]
        for i in range(0,len(wav),16*16000):
            lo=max(0,i-16000);hi=min(len(wav),i+17*16000);x=wav[lo:hi];own=net.extract(x,ctx);mix=resample_poly(resample_poly(x,1,2),2,1)[:len(x)]
            # SNR-trained checkpoint, not scale-invariant: retain its actual gain.
            rem=mix-own;paths=[];scores=[]
            for k,stem in enumerate((own,rem)):
                z=v.vector(stem);scores.append(None if z is None or not refs else float(max(np.dot(z,e) for e in refs)));path=dest/f'{i}-{k}.wav';io.save(path,asr.for_asr(stem));paths.append(str(path))
            verified=scores[0] is not None and scores[0]>=.62 and (scores[1] is None or scores[1]<.62)
            windows.append(dict(offset=base+lo/16000,start=base+i/16000,end=base+min(len(wav),i+16*16000)/16000,owner=0 if verified else None,paths=paths,scores=scores))
        rows.append(dict(id=job['id'],windows=windows));(args.output/'streams.json').write_text(json.dumps(rows,indent=2));print(job['id'],[(w['owner'],w['scores']) for w in windows],flush=True)
    v.lib.mm2t_speaker_destroy(v.handle)

if __name__=='__main__':
    p=argparse.ArgumentParser();[p.add_argument('--'+arg,required=True,type=Path) for arg in ['jobs','output','model','library','weights']]
    with torch.inference_mode():run(p.parse_args())
