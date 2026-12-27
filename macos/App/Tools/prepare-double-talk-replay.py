#!/usr/bin/env python3
"""Add a known local interjection to an actual speaker-only mic capture.

The result uses the mic-full.wav and remote-full.wav filenames expected by the
debug replay recorder. Keep a separate speaker-only replay as the control.
"""
import argparse
import math
import shutil
import wave
from array import array
from pathlib import Path
import sys


def read_pcm(path):
    with wave.open(str(path), "rb") as wav:
        if (wav.getnchannels(), wav.getsampwidth(), wav.getframerate()) != (1, 2, 16000):
            raise ValueError(f"{path} must be mono 16-bit PCM at 16000 Hz")
        samples = array("h", wav.readframes(wav.getnframes()))
    if sys.byteorder != "little":
        samples.byteswap()
    return samples


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("meeting", type=Path, help="speaker-only meeting with mic.wav and remote.wav")
    parser.add_argument("local", type=Path, help="recorded local speaker at original level")
    parser.add_argument("output", type=Path, help="new replay directory")
    parser.add_argument("--local-start", type=float, required=True)
    parser.add_argument("--duration", type=float, required=True)
    parser.add_argument("--insert-at", type=float, required=True)
    args = parser.parse_args()
    times = (args.local_start, args.duration, args.insert_at)
    if not all(math.isfinite(t) and t >= 0 for t in times):
        parser.error("times must be finite and nonnegative")
    start, count, target = (round(t * 16000) for t in times)
    mic = read_pcm(args.meeting / "mic.wav")
    local = read_pcm(args.local)
    remote = args.meeting / "remote.wav"
    if len(read_pcm(remote)) != len(mic):
        parser.error("the two meeting tracks must share the same timeline")
    if count == 0 or start + count > len(local) or target + count > len(mic):
        parser.error("the specified clip must fit inside both recordings")
    for i, value in enumerate(local[start:start + count], target):
        mixed = mic[i] + value
        if not -32768 <= mixed <= 32767:
            parser.error("mix would clip at the original level")
        mic[i] = mixed
    args.output.mkdir(parents=True, exist_ok=False)
    if sys.byteorder != "little":
        mic.byteswap()
    with wave.open(str(args.output / "mic-full.wav"), "wb") as wav:
        wav.setparams((1, 2, 16000, 0, "NONE", "not compressed"))
        wav.writeframes(mic.tobytes())
    shutil.copyfile(remote, args.output / "remote-full.wav")


if __name__ == "__main__":
    main()
