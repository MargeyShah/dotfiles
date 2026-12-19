#!/usr/bin/env python3
"""Embed-state checker for the gamdl library (agentskills: gamdl-library-ops).

Reads the lyrics atom from each file's head (no full decode) and reports:
  none   — no lyrics atom
  plain  — lyrics present, no timing stamps
  SYNCED — enhanced-LRC timestamps present ([mm:ss or <mm:ss)

Usage:
  embed-state.py <path> [<path> ...]
  embed-state.py --tree /mnt/strm/Media/Music/Lossless [--show-all]

--tree walks the tree (skips @eaDir/Playlists), prints a tally and lists
every non-SYNCED file (unless --show-all).
"""
import os
import re
import struct
import sys

STRICT = re.compile(rb"[<\[]\d{2}:\d{2}")
AUDIO_EXTS = (".m4a", ".flac", ".mp3")
HEAD_BYTES = 8 * 1024 * 1024


def embed_state(path: str) -> str:
    try:
        with open(path, "rb") as fh:
            head = fh.read(HEAD_BYTES)
    except OSError:
        return "ERR"
    idx = 0
    while True:
        i = head.find(b"\xa9lyr", idx)
        if i < 4:
            return "none"
        size = struct.unpack(">I", head[i - 4:i])[0]
        if 16 < size < 10_000_000 and i - 4 + size <= len(head):
            payload = head[i + 4:i - 4 + size]
            return "SYNCED" if STRICT.search(payload) else "plain"
        idx = i + 4


def main(argv):
    if not argv:
        print(__doc__)
        return 2
    if argv[0] == "--tree":
        if len(argv) < 2:
            print("--tree needs a root path")
            return 2
        show_all = "--show-all" in argv
        root = argv[1]
        tally = {}
        bad = []
        for dp, dn, fn in os.walk(root):
            if "@eaDir" in dp or "Playlists" in dp:
                continue
            for f in fn:
                if not f.lower().endswith(AUDIO_EXTS):
                    continue
                p = os.path.join(dp, f)
                st = embed_state(p)
                tally[st] = tally.get(st, 0) + 1
                if st != "SYNCED" or show_all:
                    bad.append((st, os.path.relpath(p, root)))
        for k in sorted(tally):
            print(f"{k:8} : {tally[k]}")
        for st, rel in sorted(bad, key=lambda x: (x[0], x[1])):
            print(f"  {st:8} {rel}")
        return 0
    for p in argv:
        print(f"{embed_state(p):8} {p}")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))