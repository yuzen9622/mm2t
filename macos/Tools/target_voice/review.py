"""Only accept a residual-lexical other-voice suggestion when a second
mic voice observed by the independent diarizer matches that estimated stem."""
import pathlib,json,sys,importlib.util,numpy as np

def module(name):
    spec=importlib.util.spec_from_file_location(name,pathlib.Path(__file__).with_name(name+'.py'));m=importlib.util.module_from_spec(spec);spec.loader.exec_module(m);return m

def run(root,subset,library,model):
    io=module('extract');fusion=module('fuse');verify=io.Verify(library,model);rows=json.loads((root/subset/'streams.json').read_text());ok={}
    for row in rows:
        ident=row['id'];source=root/'baseline'/ident/'meeting.json' if subset=='bench' else next((root/'realbase').glob('*/meeting.json'))
        m=json.loads(source.read_text());turns=m['remoteSegments'] if m.get('separatedTrack')=='me' else m.get('micSegments') or [];ids={t['speaker'] for t in turns if t['speaker']!='me'}
        refs=[np.asarray(v['values']) for s in m['speakers']+m.get('backgroundSpeakers',[]) if s['id'] in ids for v in s.get('embeddings') or s.get('briefEmbeddings') or [] if v.get('modelID')=='3dspeaker-eres2netv2-zh-cn-16k-common-eda0bf86' and len(v['values'])==192]
        for w in row['windows']:
            if w['owner'] is None or not refs:continue
            vec=verify.vector(io.load_wave(w['paths'][1-w['owner']]))
            ok[ident,w['start']]=vec is not None and max(float(np.dot(vec,v)/np.linalg.norm(v)) for v in refs)>=.62
    fusion.run(root,subset,ok);verify.lib.mm2t_speaker_destroy(verify.handle)
if __name__=='__main__':run(pathlib.Path(sys.argv[1]),sys.argv[2],pathlib.Path(sys.argv[3]),pathlib.Path(sys.argv[4]))
