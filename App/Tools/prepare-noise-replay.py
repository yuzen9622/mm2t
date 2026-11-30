#!/usr/bin/env python3
"""Build the paired input and scoring labels for score-noise-replay.py.

Requires NumPy, SciPy and ffmpeg. Supply the physically captured mic WAV, the
playback reference WAV and the original fixture plan (role, start, end, text,
source). The output directory must be new. The filtered arm uses the same input as the baseline.
"""
import argparse
import json
from pathlib import Path
import subprocess

import numpy as np
from scipy.io import wavfile
from scipy.signal import correlate


def pcm(samples):
    return np.clip(np.rint(samples), -32768, 32767).astype(np.int16)


def noise_samples(rng, count, kind):
    white = rng.normal(size=count)
    if kind == 'smoothed-white':
        return np.convolve(white, np.ones(6) / 6, 'same')
    # Pink noise has a power spectrum proportional to 1/f.
    spectrum = np.fft.rfft(white)
    spectrum[0] = 0
    spectrum[1:] /= np.sqrt(np.arange(1, len(spectrum)))
    return np.fft.irfft(spectrum, n=count)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("mic", "reference", "plan", "output"):
        parser.add_argument(name, type=Path)
    parser.add_argument('--noise', choices=['smoothed-white', 'pink'], default='smoothed-white',
                        help='noise mixed with speech at 0 dB SNR (default reproduces the original fixture)')
    args = parser.parse_args()
    rate, mic = wavfile.read(args.mic)
    ref_rate, source = wavfile.read(args.reference)
    if (rate, ref_rate) != (16000, 16000) or any(
        x.ndim != 1 or x.dtype != np.int16 for x in (mic, source)
    ):
        parser.error("both WAV files must be mono 16-bit PCM at 16 kHz")
    if len(source) < 15 * rate or len(mic) < 35 * rate:
        parser.error("alignment requires 15 seconds of reference and 35 seconds of capture")
    alignment = correlate(mic[:35*rate].astype(float), source[:15*rate].astype(float),
                          mode="valid", method="fft")
    offset = int(np.argmax(np.abs(alignment)))
    plan = json.loads(args.plan.read_text())
    rng = np.random.default_rng(17)
    pieces = [np.zeros(3 * rate, dtype=np.int16)]
    labels = []
    cursor = len(pieces[0])

    def append(samples, text, condition):
        nonlocal cursor
        labels.append([condition, text, cursor / rate, (cursor + len(samples)) / rate])
        pieces.extend([samples, np.zeros(rate, dtype=np.int16)])
        cursor += len(samples) + rate

    for role, start, end, text, _ in plan:
        if any(other != role and a < end and b > start for other, a, b, _, _ in plan):
            continue
        first, last = int(start * rate) + offset, int(end * rate) + offset
        if not 0 <= first < last <= len(mic):
            parser.error("a reference clip falls outside the aligned recording")
        clean = mic[first:last].astype(float)
        noise = noise_samples(rng, len(clean), args.noise)
        noise *= np.sqrt(np.mean(clean**2) / np.mean(noise**2))
        append(pcm(clean + noise), text, "noisy")
        append(pcm(clean * 0.25), text, "quiet")
        append(pcm(clean), text, "clean")
    if not labels:
        parser.error("no nonoverlapping reference clips")
    if args.noise == 'pink':
        noise = noise_samples(rng, 8 * rate, args.noise)
        append(pcm(noise * (190 / np.sqrt(np.mean(noise**2)))), "", "noise-only")
    else:
        append(rng.normal(0, 190, 8 * rate).astype(np.int16), "", "noise-only")
    baseline = np.concatenate(pieces)
    args.output.mkdir(parents=True, exist_ok=False)
    raw = args.output / "baseline.wav"
    filtered = args.output / "filtered.wav"
    wavfile.write(raw, rate, baseline)
    subprocess.run(["ffmpeg", "-hide_banner", "-loglevel", "error", "-i", str(raw),
                    "-af", "afftdn=nr=10:nf=-38:tn=1", str(filtered)], check=True)
    processed_rate, processed = wavfile.read(filtered)
    if processed_rate != rate or processed.shape != baseline.shape:
        raise ValueError("the filter changed the recording timeline")
    gap = np.zeros(2 * rate, dtype=np.int16)
    combined = np.concatenate((baseline, gap, processed))
    wavfile.write(args.output / "mic-full.wav", rate, combined)
    wavfile.write(args.output / "remote-full.wav", rate, np.zeros_like(combined))
    manifest = {"noise": args.noise, "seed": 17, "cases": labels, "shift": (len(baseline) + len(gap)) / rate}
    (args.output / "noise-labels.json").write_text(json.dumps(manifest, ensure_ascii=False))


if __name__ == "__main__":
    main()
