#!/usr/bin/env python3
"""Check that two overlapping phrases survived a native App replay as distinct speakers.

Checks foreground text, timing, originating track and assigned speaker. Pass
--local only for the double-talk replay. The speaker-only control additionally
requires all foreground speech to belong to a single speaker.
"""
import argparse
import json
from pathlib import Path
import sys
import unicodedata


def normalized(text):
    return "".join(c for c in unicodedata.normalize("NFKC", text).casefold() if c.isalnum())


def occurrences(streams, phrase):
    hits = []
    for speaker, entries in streams.items():
        text = ""
        bounds = []
        for entry in sorted(entries, key=lambda e: e["range"]["start"]):
            token = normalized(entry["text"])
            text += token
            bounds.extend([entry["range"]] * len(token))
        index = text.find(phrase)
        while index >= 0:
            hits.append((speaker, bounds[index]["start"], bounds[index + len(phrase) - 1]["end"]))
            index = text.find(phrase, index + len(phrase))
    return hits


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("meeting", type=Path)
    parser.add_argument("--remote", required=True, help="reference phrase as transcribed in Traditional Chinese")
    parser.add_argument("--local", help="independent near-end phrase")
    parser.add_argument("--start", required=True, type=float, help="earliest acceptable phrase onset")
    parser.add_argument("--end", required=True, type=float, help="latest acceptable phrase end")
    args = parser.parse_args()
    if args.end <= args.start:
        parser.error("the time window must have a positive duration")
    meeting = json.loads(args.meeting.read_text())
    if "completed" not in meeting["status"]:
        sys.exit("meeting processing did not complete")
    foreground = {}
    for line in meeting["utterances"]:
        foreground.setdefault(line["speaker"], []).extend(line.get("words") or [line])
    expected = [("remote", args.remote)] + ([("local", args.local)] if args.local else [])
    roles = set()
    errors = []
    for role, phrase in expected:
        phrase = normalized(phrase)
        if not phrase:
            parser.error("each phrase must contain words")
        track = "me" if role == "local" else "remote"
        content = meeting["transcription"][track]["content"]
        words = (content["unlabeled"]["_0"] if "unlabeled" in content
                 else [entry["word"] for entry in content["labeled"]["_0"]])
        source_hits = occurrences({track: words}, phrase)
        if not any(args.start <= start <= end <= args.end for _, start, end in source_hits):
            errors.append(f"{role} was not recognized on the expected input track in the reference window")
        hits = occurrences(foreground, phrase)
        print(role, hits)
        if len(hits) != 1:
            errors.append(f"{role} occurred {len(hits)} times in the foreground transcript")
            continue
        speaker, start, end = hits[0]
        if not args.start <= start <= end <= args.end:
            errors.append(f"{role} was timestamped outside the reference window")
        segments = meeting.get("micSegments" if role == "local" else "remoteSegments") or []
        if not (role == "local" and speaker == "me") and not any(
            seg["speaker"] == speaker and seg["range"]["start"] <= end and start <= seg["range"]["end"]
            for seg in segments
        ):
            errors.append(f"{role} was attributed to {speaker} outside its expected track's speaker turns")
        if speaker in roles:
            errors.append("both phrases were attributed to the same speaker")
        roles.add(speaker)
    if not args.local and len({u["speaker"] for u in meeting["utterances"]}) != 1:
        errors.append("the speaker-only control produced multiple foreground speakers")
    if errors:
        sys.exit("\n".join(errors))


if __name__ == "__main__":
    main()
