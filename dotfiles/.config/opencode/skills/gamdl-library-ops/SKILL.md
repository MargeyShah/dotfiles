---
name: gamdl-library-ops
description: >-
  Use when maintaining the gamdl Apple Music library on Pistachio (music root
  /mnt/strm/Media/Music): refetching tracks, verifying lyrics embeds,
  quarantine rounds, APM cloud library sync (add/delete/playlists), the
  Karaoke playlist, DB prune/reconcile, and dupe scans (edition-level,
  artist-alias, cross-release). Triggers: library cleanup, lyrics refetch,
  "sync my APM library", karaoke playlist, quarantine round, dupe scan,
  gamdl daily-job issues, "why is a song missing lyrics".
metadata:
  provenance: fleet-learning
  captured: 2026-12-19
---

# gamdl library operations (Pistachio)

Binding policy lives in `~/projects/<gh-owner>/gamdl/library-cleanup/agents.md` — read it
first; it owns the rules (owner-verbatim decisions, tree symmetry, Atmos
subset invariant, edition-level-only dedupe). This skill is the procedural
layer: exact commands, wrappers, and verification patterns. `<gh-owner>` is
the owner's GitHub account — the literal value lives only in the owner's
untracked local notes (Art. 7: fleet content carries zero business
identifiers).

## Layout

| What | Where |
|---|---|
| Work artifacts (ALWAYS here, never scatter in `~`) | `~/projects/<gh-owner>/gamdl/library-cleanup/` |
| Binding rules / owner decisions | `library-cleanup/agents.md` |
| Round history (append a section each round) | `library-cleanup/ACTION-PLAN.md` |
| Music root | `/mnt/strm/Media/Music/{Atmos,Lossless,Lossy,Playlists}` |
| Quarantine (reversible moves land here) | `/mnt/strm/Media/Dupes-quarantine/APM-cleanup-20261215/` |
| Quarantine manifest | `library-cleanup/local-quarantine-manifest.csv` — cols `ts,src,dst,reason,round` |
| gamdl DB | `~/docker/apps/gamdl/gamdl_conf/media.sqlite3` — paths are Music-root-relative |
| gamdl config | `~/docker/apps/gamdl/gamdl_conf/config.yml` (mounted at `/config/.gamdl/`) |
| Nightly job | root crontab `0 0 * * *` → `~/docker/scripts/gamdl-daily.sh` |
| gamdl fork | `~/projects/<gh-owner>/gamdl` (<gh-owner>/gamdl; upstream `glomatico/gamdl`) |
| Tier-2 docs/artifacts | `library-cleanup/` inside the fork (gitignored; manifests, backups, archives — symlink layer removed 2026-12-20, use the canonical fork path) |

## Ground rules (never violate)

- **Never delete media.** Quarantine with manifest rows; reversible.
- **DB backup before any SQL/prune** (`media.sqlite3.bak-<round>`).
- **Canary-first for every cloud op** (one item, verify, then batch).
- **One Apple-device container at a time** — cloud/refetch ops serialize
  (see `references/wrappers.md`).
- **Cuts span ALL trees + cloud** (Atmos + Lossless/Lossy + APM library);
  Atmos ⊆ Lossless∪Lossy at song level (artist+title, any edition).
- **Edition-level dedupe only** — never quarantine individual tracks to
  reconcile album editions; keep the fuller edition whole.
- Owner gets chat summaries, not CSV links.

## 1. Refetch tracks (strict codec per tree)

Runner: `/tmp/opencode/root/r31-refetch.sh <urls-file> <codec> <suffix>`
(codec `alac` for Lossless, `atmos` for Atmos, `aac` for Lossy; URLs file
lives in `library-cleanup/`, one `https://music.apple.com/us/song/<id>` per
line). Flags are deliberate: strict `--song-codec` (priority lists cause
codec drift), `--overwrite`, `--no-lyrics-file` (no sidecars), `--codec-dirs`.

Retry pattern for failures: up to 3 attempts, 120s gaps (owner-confirmed).
`OSError: Directory not empty` on temp-dir cleanup is a harmless NFS quirk —
verify the output file (duration + embed) before retrying.

After any refetch: verify embeds (operation 2), then re-run the Karaoke scan
(operation 5) if synced embeds changed.

**Before refetching a scope built from catalog matching, VALIDATE the
matches** (`cloudtools/scope-audit.py` pattern): for each scope entry, fetch
the catalog entry and compare artist+title against the file path. Title-only
matching silently maps same-title songs to the WRONG recording (album-vs-live,
remix-vs-original, same-title-different-artist) — gamdl then writes the
catalog song to ITS canonical path, leaving the target file untouched and
re-ripping an unrelated file. Compilation placements (file artist
"Compilations" vs catalog's real artist) are correct matches, not errors.
Unmatched-in-catalog songs (niche remixes/live versions/instrumentals) get
NO refetch — instrumentals need no lyrics; document and move on.

## 2. Verify lyrics embeds

`scripts/embed-state.py <path...|--tree <music-root>/<tree>>` reports
`none | plain | SYNCED` per file (SYNCED = enhanced-LRC timestamps present).
`--tree` takes the FULL path (e.g. `/mnt/strm/Media/Music/Lossless`) — a bare
tree name walks nothing and prints an empty tally (reads as all-SYNCED).

Classification truth (hard-won — read before trusting any classifier):
- Apple TTML carries `itunes:timing="Word"|"Line"|"None"`. **`"None"` means
  UNSYNCED** — a `(\w+)` regex matches it and misclassifies plain songs as
  line-synced (caused a 163-song false-alarm round). Always exclude None.
- A song's *catalog* lyrics may be plain; plain embed is then the CORRECT
  end state — not a gap.
- The regular (non-syllable) lyrics endpoint mirrors sync state: timed TTML
  for synced songs, untimed for plain.
- Config `output.embedded_lyrics_format: enhanced-lrc` IS honored (verified
  by scratch test); it degrades word-timed → A2 LRC, line-timed → line LRC.

## 3. Quarantine round

1. Verify the canonical twin exists (and is healthy) BEFORE moving anything —
   stale orphans are only safe when a canonical copy exists elsewhere
   (artist-spelling variants, old-naming legacy files, edition supersessions).
2. Move to quarantine preserving tree structure; append manifest rows
   (round-tagged; use Python `csv` — commas in reasons break naive writes).
3. DB rows for moved paths become stale → backup, then
   `gamdl database prune --dry-run` → `--yes` → `info` (expect missing=0).
   Prune count should match the move count exactly; investigate mismatches.

## 4. Cloud ops (APM library)

Canary-first; see `references/cloud-ops.md` for endpoints, batch files,
logging, and the playlist tools. Deletion log:
`library-cleanup/cloud-deletion-log.csv`. Add log: `cloud-addition-log.csv`.
`cloud_add.py --batch` reads `/artifacts/add-plan.json` (=
`library-cleanup/add-plan.json`, NOT `cloudtools/add-plan.json`) with keys
`catalog_id`, `name`, `album`.

- **Album deletes CASCADE to child song items.** Before batching album-kind
  deletes: canary-delete ONE album, re-enumerate, verify every keeper song
  under any deleted album survived; abort on loss. "Keep the song, drop the
  album" is impossible when the song has no other catalog placement — keep
  the (now single-track) album item instead.
- Cloud album names differ from local folder names (`Love __ Chaos` →
  `Love // Chaos`; comp placements may be artist-attributed, not "Various").
  Build delete batches from the album map + rich inventory, verify against
  the expected set, and make song-item matching artist-aware (same-title
  albums by other artists — e.g. two "Thrive" albums — must not be swept).
- Never mask container rc through a pipe (`cmd | tail; echo $?` reports
  tail's status — a device-lock crash read as rc=0). Run, capture rc, then
  tail the output file.

## 5. Karaoke playlist

Every song with embedded synced enhanced-LRC (word or line; CJK synced
included; instrumentals/plain excluded). Nightly chain in `gamdl-daily.sh`:
scan (`~/docker/scripts/karaoke-playlist.py` → `Playlists/Karaoke.m3u8` +
`karaoke-songs.json`) → cloud sync (`cloudtools/karaoke-sync.py`, additive,
playlist `p.3VKWEz3iLMbWxV`, gid header in the m3u8) → playlist export →
plex-mirror. Local-only legacy rips without a cloud library item can't enter
the APM playlist (report-only).

`karaoke-sync.py` resolves membership from the `cloud-inventory-after.json`
snapshot — after any bulk library change (adds/deletes), REFRESH the
inventory before syncing, or new items silently don't join the playlist
(198 adds registered only 5 until the stale snapshot was replaced).

## 6. Dupe scans

- **Edition-level** sets: `library-cleanup/scripts/edition-dedupe-analysis.py`
  (directory-keyed). Plan doc: `EDITION-DEDUP-PLAN-R31.md`.
- **Artist-alias / cross-release** dupes: `scripts/crossartist-dupe-scan.py`
  (same normalized title, different artist strings, duration prefilter,
  waveform corr ≥0.99). Catalog-id-keyed scans are blind to these BY DESIGN
  (KDrew/Kevin Drew lesson: same recording, two artist spellings, two
  catalogs — every exact-string scan missed it).
- Deep waveform scan groups by (tree, artist, title) — it does NOT compare
  across artist spellings; run the cross-artist scan too.

## Gotchas

- Device lock: zombie containers from killed shells hold it —
  `sudo -n /tmp/opencode/root/dps.sh stop <name>`; list with `dps.sh ps -a`.
- `docker events ... | tail` pipelines never terminate (tail waits for EOF
  on a stream) — kill promptly, don't leave monitors running.
- DB `songs.title_id` = catalog id; join via `media_files.file_id`.
- Old-naming/legacy files (`1-07 Track.flac`, old artist spellings) are often
  UNTRACKED orphans — the refetch writes canonical paths and leaves them;
  they're quarantine candidates, not refetch targets (verify canonical first).
- gamdl writes canonical album names — a refetch can create a NEW folder
  beside an old-naming one (Maroon 5 `V (Deluxe Version)` → `V (Deluxe)`);
  the old folder then becomes a stale orphan. CASE MATTERS: the catalog's
  exact casing wins (Maggie Lindemann `Suckerpunch (Deluxe Version)` →
  `SUCKERPUNCH (deluxe version)`). After a refetch, `find -ipath` for
  case-variant folders before verifying embeds. Consolidation recipe:
  waveform-confirm same recording → move the better rip into the
  established folder under the album's naming convention → DB: delete the
  stale row, repoint the new row (`media_files.path`), verify count=1 →
  manifest rows. (A sidecar `.lrc` seen next to a refetched track was
  Jellyfin's LyricManager, NOT gamdl — see Sidecars below.)
- Sidecars: owner rule (supersedes earlier CJK exclusion): remove ALL
  sidecars whose sibling media carries embedded lyrics (no language/
  format exclusions). Executed 2026-12-16: 3,100 removed, log CSV written
  first (`lrc-sidecar-removal-log-20261216.csv`). RESURRECTION SOLVED
  2026-12-17: Jellyfin 12.x LyricManager re-wrote 3,099 sidecars on
  rescan — library option "Save lyrics into media folders"
  (SaveLyricsWithMedia) is ON; its log lines "Saving lyrics to
  /data/Music/…" match the file count exactly (fetcher-paced ~1,000/hr).
  Before re-deleting, disable that option (Dashboard > Libraries > music
  library > Manage Library) or they cycle back. gamdl `--no-lyrics-file`
  verified working (A/B flag test on the image wrote no sidecars).
- `sudo -n` only works for `/tmp/opencode/root/*` wrappers — anything else
  needs the owner's terminal.

## References

- `references/wrappers.md` — root wrappers, device lock, container patterns.
- `references/verification.md` — embed/dupe/orphan verification recipes.
- `references/cloud-ops.md` — add/delete/playlist/karaoke command details.