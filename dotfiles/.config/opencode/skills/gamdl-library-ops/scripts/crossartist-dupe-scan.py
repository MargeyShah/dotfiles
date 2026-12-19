#!/usr/bin/env python3
"""Cross-artist same-title dupe scan (agentskills: gamdl-library-ops).

Catches artist-alias / cross-release dupes that catalog-id-keyed and
(tree,artist,title)-keyed scans are blind to by design (KDrew/Kevin Drew
lesson: same recording, two artist spellings, two catalogs).

Method: group audio files by normalized title across trees; for every pair
with DIFFERENT artist strings, prefilter by duration (±2s), then compare
waveforms (30s mono 8kHz decode); report corr >= threshold.

Usage:
  crossartist-dupe-scan.py [--root /mnt/strm/Media/Music]
                           [--threshold 0.99] [--secs 30] [--jobs 4]

Requires: ffprobe + ffmpeg on PATH. Prints pairs, then a summary.
"""
import argparse
import itertools
import math
import os
import re
import struct
import subprocess
import sys

AUDIO_EXTS = (".m4a", ".flac", ".mp3")


def norm(s: str) -> str:
    s = re.sub(r"\.(m4a|flac|mp3)$", "", s, flags=re.I)
    s = re.sub(r"^[0-9]{1,3}[\s._-]+", "", s)
    return re.sub(r"[^a-z0-9]", "", s.lower())


def duration(path: str):
    try:
        out = subprocess.run(
            ["ffprobe", "-v", "error", "-show_entries", "format=duration",
             "-of", "default=noprint_wrappers=1", path],
            capture_output=True, text=True, timeout=30).stdout
        return float(out.split("=")[1])
    except Exception:
        return None


def wave(path: str, secs: int):
    try:
        out = subprocess.run(
            ["ffmpeg", "-v", "error", "-i", path, "-t", str(secs),
             "-ac", "1", "-ar", "8000", "-f", "s16le", "-"],
            capture_output=True, timeout=90).stdout
        if not out:
            return None
        return struct.unpack(f"<{len(out)//2}h", out[:len(out)//2*2])
    except Exception:
        return None


def corr(a, b) -> float:
    n = min(len(a), len(b))
    if n < 8000:
        return 0.0
    dot = sum(a[i] * b[i] for i in range(n))
    na = math.sqrt(sum(x * x for x in a[:n]))
    nb = math.sqrt(sum(x * x for x in b[:n]))
    return dot / (na * nb) if na and nb else 0.0


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", default="/mnt/strm/Media/Music")
    ap.add_argument("--trees", default="Atmos,Lossless,Lossy")
    ap.add_argument("--threshold", type=float, default=0.99)
    ap.add_argument("--secs", type=int, default=30)
    args = ap.parse_args()

    files = []
    for tree in args.trees.split(","):
        base = os.path.join(args.root, tree)
        for dp, dn, fn in os.walk(base):
            if "@eaDir" in dp or "Playlists" in dp:
                continue
            for f in fn:
                if f.lower().endswith(AUDIO_EXTS):
                    rel = os.path.relpath(os.path.join(dp, f), base)
                    parts = rel.split(os.sep)
                    if len(parts) >= 3:
                        files.append((tree, parts[0], parts[-1],
                                      os.path.join(dp, f)))

    by_title = {}
    for t, a, fn, p in files:
        by_title.setdefault(norm(fn), []).append((t, a, fn, p))

    pairs = [(title, x, y)
             for title, grp in by_title.items() if len(grp) > 1
             for x, y in itertools.combinations(grp, 2)
             if x[1].lower() != y[1].lower()]
    print(f"files: {len(files)} | cross-artist same-title pairs: {len(pairs)}",
          file=sys.stderr)

    cand = []
    for title, x, y in pairs:
        dx, dy = duration(x[3]), duration(y[3])
        if dx and dy and abs(dx - dy) > 2.0:
            continue
        cand.append((title, x, y))
    print(f"duration-compatible: {len(cand)} — waveforming...", file=sys.stderr)

    hits = 0
    for i, (title, x, y) in enumerate(cand):
        wx, wy = wave(x[3], args.secs), wave(y[3], args.secs)
        if wx and wy:
            c = corr(wx, wy)
            if c >= args.threshold:
                hits += 1
                print(f"[{title}] corr={c:.4f}")
                print(f"    {x[0]}|{x[1]}|{x[2]}")
                print(f"    {y[0]}|{y[1]}|{y[2]}")
        if (i + 1) % 50 == 0:
            print(f"  ...{i+1}/{len(cand)}", file=sys.stderr)
    print(f"=== same-recording cross-artist dupes (corr>={args.threshold}): {hits} ===")


if __name__ == "__main__":
    main()