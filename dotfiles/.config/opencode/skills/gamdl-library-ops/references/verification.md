# Verification recipes

## Embed state (lyrics)

`scripts/embed-state.py` — the canonical checker. Reads the `©lyr` atom from
the file head (no full decode), classifies:

- `none` — no lyrics atom
- `plain` — lyrics present, no timing stamps
- `SYNCED` — enhanced-LRC timestamps (`[mm:ss` or `<mm:ss`) present

Usage: `embed-state.py <path> [<path>...]` or `embed-state.py --tree
/mnt/strm/Media/Music/Lossless` (walks a tree, prints tallies + non-SYNCED
list). Note: legacy `.flac` files may carry lyrics in different atom layouts —
spot-check with ffprobe/ffmpeg if a flac reports unexpectedly.

## Lyrics-availability truth (catalog side)

The APM syllable endpoint returns TTML with `itunes:timing="Word"|"Line"|
"None"`. Classification rules (from the fixed `cloudtools/none-lyrics-check.py`):

1. `timing="Word"` → word-synced
2. `timing` present and not `None` → line-synced
3. else `<p ... begin=` present → line-synced
4. else → **plain**

The classic bug: `re.compile(rb'itunes:timing="(\w+)"')` matches `"None"` and
the old code returned line-synced for it — 163/190 of a refetch scope were
false alarms. Any lyrics classifier MUST exclude `None`.

Cross-check a song's actual catalog content:
`sudo -n /tmp/opencode/root/r29-cloud.sh apm-lyrics.py <catalog_id> 400`
(dumps regular + syllable TTML heads).

## Stale-orphan detection (before quarantine)

A file is a quarantine candidate when ALL hold:

1. Untracked or duplicate: not in `media_files`, OR a canonical twin exists
   (same title under a different artist spelling / edition / naming).
2. Canonical twin verified healthy (exists; for lyrics gaps: twin carries the
   SYNCED embed).
3. Not the lone copy of a distinct recording (instrumentals, remixes, alt
   masters — these are NEVER orphans just because their folder looks legacy).

Waveform correlation (ffprobe/ffmpeg decode, ~30s mono 8kHz excerpt) settles
"same recording" questions — corr ≥0.99 = same recording.

## Dupe scans (three layers — run all three)

1. **Deep waveform scan** (existing library tooling): groups by
   (tree, normalized artist, title). BLIND to artist-spelling variants.
2. **Cross-artist scan**: `scripts/crossartist-dupe-scan.py` — same
   normalized title, DIFFERENT artist strings, duration prefilter (±2s),
   waveform corr ≥0.99. Catches KDrew/Kevin Drew-class alias dupes.
3. **Cloud-side**: group inventory songs by (normalized artist, title,
   album); >1 item with differing catalog ids = cross-release dupe candidate.
   Inventory files go stale fast — re-enumerate before trusting
   `cloud-inventory-*.json` (a deleted item can still appear).

Edition-level sets (different album versions of the same album): analyze with
`library-cleanup/scripts/edition-dedupe-analysis.py`; owner rules live in
`library-cleanup/agents.md` §2 (edition-level only, fuller edition wins).

## DB reconcile

```sh
# backup first
cp ~/docker/apps/gamdl/gamdl_conf/media.sqlite3 \
   ~/docker/apps/gamdl/gamdl_conf/media.sqlite3.bak-<round>
cd ~/docker
sudo -n /tmp/opencode/root/dps.sh compose run --rm gamdl database prune --dry-run
sudo -n /tmp/opencode/root/dps.sh compose run --rm gamdl database prune --yes
sudo -n /tmp/opencode/root/dps.sh compose run --rm gamdl database info
```

Expected: `Missing files: 0` after prune. Prune count should equal the number
of files you moved out; investigate any mismatch (could mean unrelated
orphans — check against quarantine before assuming).

## Atmos subset invariant

Atmos ⊆ Lossless∪Lossy AT SONG LEVEL (same artist+title anywhere in
Lossless/Lossy — edition-name variants and single-vs-album placements
satisfy it). Scan: for each Atmos file, normalized (artist, title) must
appear in the Lossless/Lossy index. Path-identical twins are NOT required.