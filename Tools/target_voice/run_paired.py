#!/usr/bin/env python3
"""Prepare a private, offline benchmark and evaluate ordinary vs. extracted-voice word ownership.
Run from the mm2t checkout on macOS. All derived audio stays under the new --output directory.
"""
import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import uuid


def main():
    p = argparse.ArgumentParser(description=__doc__)
    for arg in ['fixtures', 'output', 'models', 'architecture', 'conv-weights', 'beam-weights', 'speaker-library']:
        p.add_argument('--' + arg, type=Path, required=True)
    args = p.parse_args()
    root, data, tools = args.output.resolve(), args.fixtures.resolve(), Path(__file__).resolve().parent
    root.mkdir(parents=True, exist_ok=False)
    baseline, tmp = root / 'baseline', root / 'tmp'
    baseline.mkdir(); tmp.mkdir(); (baseline / '.target-voice-fixture').touch()
    env = dict(os.environ, TMPDIR=str(tmp), MM2T_KEYCHAIN_TESTS='0', HOLDOUT_MODELS=str(args.models.resolve()),
               LOCAL_BREEZE_FOLDER=str(args.models.resolve() / 'transcription/breeze-asr-25-ggml-q8_0'))
    for key in ('PROBE_QWEN', 'DIAGNOSE_UNVERIFIED', 'REAL_MEETING_ID', 'EXTRACTION_BASELINE',
                'EXTRACT_ASSIGN', 'MEETINGS_FOR_ASSIGN', 'VERIFY_EXTRACT_DELETE', 'SEPARATED_STREAMS'):
        env.pop(key, None)
    rows = json.loads((data / 'controlled.json').read_text()); jobs = []
    for row in rows:
        ident = row['id']; assert str(uuid.UUID(ident)).upper() == ident.upper()
        assert Path(row['enrollment']).name == row['enrollment']
        source = data / 'old' / ident; dest = baseline / ident
        dest.mkdir(); meeting = json.loads((source / 'meeting.json').read_text()); meeting.pop('attribution', None)
        (dest / 'meeting.json').write_text(json.dumps(meeting, ensure_ascii=False))
        for name in ('mic.wav', 'remote.wav'): shutil.copy2(source / name, dest / name)
        jobs.append(dict(id=ident, wav=str(dest / 'mic.wav'), enrollment=str(data / row['enrollment'])))
    jobfile = root / 'bench-jobs.json'; jobfile.write_text(json.dumps(jobs))

    def swift(test, **extra):
        subprocess.run(['swift', 'test', '--filter', test], check=True, env=dict(env, **{k: str(v) for k, v in extra.items()}))

    def py(script, *argv):
        subprocess.run([sys.executable, '-I', str(tools / script), *map(str, argv)], check=True, env=env)

    swift('TargetVoiceReplay/baseline', EXTRACTION_BASELINE=baseline, SOURCE_FIXTURES=data)
    speaker = args.models / 'eres2netv2-eda0bf86.onnx'
    py('extract.py', '--jobs', jobfile, '--output', root/'bench', '--architecture', args.architecture,
       '--weights', args.conv_weights, '--library', args.speaker_library, '--model', speaker)
    py('residual.py', root, 'bench')
    py('dual.py', root, 'bench', args.beam_weights, speaker, args.speaker_library)
    dual = root/'bench-distinct'; dual.mkdir()
    shutil.copy2(root/'bench-dual/streams.json', dual/'streams.json')
    for name in ('bench-distinct', 'bench-residual'):
        swift('ExperimentalSeparatedRecognition/decodeVerifiedStreams', SEPARATED_STREAMS=root/name/'streams.json')
        swift('TargetVoiceReplay/attribute', EXTRACT_ASSIGN=root/name, MEETINGS_FOR_ASSIGN=baseline)
    py('evidence.py', root, 'bench'); py('review.py', root, 'bench', args.speaker_library, speaker)
    py('materialize.py', baseline, root/'bench-review.json', root/'review')
    swift('TargetVoiceReplay/deleteInIndependentCopies', VERIFY_EXTRACT_DELETE=root/'review')
    print('Review meetings:', root/'review', '\nIndependent deletion checks:', root/'review/delete-outcomes.json')


if __name__ == '__main__': main()
