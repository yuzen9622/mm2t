#!/usr/bin/env python3
"""Score paired denoising runs against the Chinese reference phrases.

The App processes one recording containing baseline and processed copies of the
same microphone samples. The labels JSON contains cases [condition, reference,
start, end] in seconds and the time offset of the processed copy ("shift").
Score raw microphone recognition so summary/cleanup edits do not affect CER.
"""
import argparse
from collections import Counter
from functools import lru_cache
import json
from pathlib import Path
import shutil
import subprocess


def distance(reference, recognized):
    row = list(range(len(recognized) + 1))
    for i, char in enumerate(reference, 1):
        following = [i]
        for j, other in enumerate(recognized, 1):
            following.append(min(row[j] + 1, following[-1] + 1,
                                 row[j - 1] + (char != other)))
        row = following
    return row[-1]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('meeting', type=Path)
    parser.add_argument('labels', type=Path)
    parser.add_argument('--single', action='store_true',
                        help='score a meeting containing one arm, such as the standalone baseline WAV')
    args = parser.parse_args()
    converter = shutil.which('uconv') or '/opt/homebrew/opt/icu4c/bin/uconv'
    if not Path(converter).is_file():
        parser.error('ICU uconv is required to normalize Traditional and Simplified Chinese')

    @lru_cache(None)
    def normalize(text):
        simplified = subprocess.run([converter, '-x', 'Traditional-Simplified'], input=text,
                                    capture_output=True, text=True, check=True).stdout
        return ''.join(c.lower() for c in simplified if c.isalnum())

    meeting = json.loads(args.meeting.read_bytes())
    labels = json.loads(args.labels.read_bytes())
    content = meeting['transcription']['me']['content']
    words = content['unlabeled']['_0'] if 'unlabeled' in content else [
        w['word'] for w in content['labeled']['_0']
    ]
    arms = [('recording', 0)] if args.single else [('original', 0), ('denoised', labels['shift'])]
    for arm, offset in arms:
        sizes, edits, seconds, counts = Counter(), Counter(), Counter(), Counter()
        for condition, reference, a, b in labels['cases']:
            start, end = a + offset, b + offset
            # The replay leaves a one-second guard on each case. Allow timing
            # variation while keeping the windows disjoint.
            hypothesis = ''.join(
                w['text'] for w in words
                if start - .35 <= (w['range']['start'] + w['range']['end']) / 2 <= end + .35
            )
            reference, hypothesis = normalize(reference), normalize(hypothesis)
            sizes[condition] += len(reference)
            edits[condition] += distance(reference, hypothesis)
            seconds[condition] += b - a
            counts[condition] += 1
        for condition in counts:
            if sizes[condition]:
                print(arm, condition, f'{counts[condition]} clips, CER {edits[condition]}/{sizes[condition]}')
            else:
                print(arm, condition, f'{edits[condition]} inserted characters in {seconds[condition]:g}s')

    if args.single:
        # This also counts text outside annotation windows. Provider timestamps can
        # move a whole utterance into an adjacent window even when the words match.
        reference = normalize(''.join(text for _, text, _, _ in labels['cases']))
        hypothesis = normalize(''.join(w['text'] for w in words))
        if reference:
            print('recording full transcript', f'CER {distance(reference, hypothesis)}/{len(reference)}')


if __name__ == '__main__':
    main()
