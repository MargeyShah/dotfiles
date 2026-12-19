# Cloud ops (APM library)

All run through `sudo -n /tmp/opencode/root/r29-cloud.sh <tool.py> [args]`
(one Apple-device container at a time). Tools live in
`~/projects/<gh-owner>/gamdl/library-cleanup/cloudtools/`.

## Ids: catalog vs library

- **catalog_id** (numeric, e.g. `1584173516`) — store identity; what you
  search/look up and what `cloud_add` posts.
- **library_id** (`i.*` songs, `l.*` albums, `p.*` playlists) — the owner's
  library membership; what `cloud_delete` removes.
- Inventory snapshots (`cloud-inventory-*.json`) map catalog→library; they go
  STALE after any delete/add — re-enumerate (`cloud_songs_rich.py`) before
  trusting them.

## Delete (canary-first, always)

Batch file `cloudtools/deletion-batch.json`:
`[{"library_id","kind":"songs|albums|playlists|music-videos","title",
"artist","class","reason"}]`

```sh
# 1. canary ONE item, verify 204/404 + gone from a fresh enumeration
sudo -n /tmp/opencode/root/r29-cloud.sh cloud_delete.py --canary <library_id>
# 2. batch the rest (~1/s, aborts on auth errors)
sudo -n /tmp/opencode/root/r29-cloud.sh cloud_delete.py --batch
```

Log: `cloud-deletion-log.csv` (ts,kind,library_id,title,artist,class,reason,
status,http). Back up the batch file before swapping it (`*.pre-<round>`).
NO documented removal endpoint for playlist membership — playlist sync is
additive + stale-report only.

## Add

`cloud_add.py` reads **`/artifacts/add-plan.json`** =
`library-cleanup/add-plan.json` (NOT `cloudtools/add-plan.json` — this exact
path mismatch silently added nothing for a whole round). Entries need keys
`catalog_id`, `name`, `album` (a `reason` key is tolerated).

```sh
sudo -n /tmp/opencode/root/r29-cloud.sh cloud_add.py --canary <catalog_id>
sudo -n /tmp/opencode/root/r29-cloud.sh cloud_add.py --batch
```

Canary tries header variants (cookie / music-user-token / both), records the
working variant in `add-variant.txt`, and verifies presence (library
membership can lag minutes — "NOT FOUND (may lag)" is not failure).
Log: `cloud-addition-log.csv`.

## Playlists / Karaoke

- Karaoke cloud playlist: `p.3VKWEz3iLMbWxV`; the local m3u8
  (`/mnt/strm/Media/Music/Playlists/Karaoke.m3u8`) carries the gid as
  `#Gamdl-APPLE-MUSIC-ID:<pid>` (karaoke-sync.py writes/needs it; the
  canary container has no /music mount — write the header manually if a
  canary run skips it).
- `karaoke-sync.py [--canary]` — create-if-missing + ADDITIVE sync from
  `karaoke-songs.json` (needs catalog ids; unmapped local-only songs are
  report-only). Add endpoint: `POST /v1/me/library/playlists/{pid}/tracks`
  body `{"data":[{"id":"<libraryId>","type":"library-songs"}]}`.
- `karaoke-playlist.py` (`~/docker/scripts/`) — local scan → m3u8 + JSON.
  Definition: embedded synced enhanced-LRC (word OR line; CJK synced
  included; instrumentals and plain-text excluded).
- `playlist_export.py` — cloud playlists → local m3u8s; indexes by BOTH
  `p.*` and `pl.u-*` ids; skips m3u8 files without a gid header.
- Nightly chain (`gamdl-daily.sh`): rip → karaoke scan → karaoke sync →
  export → plex-mirror (`~/docker/scripts/plex-mirror.py --only <name>`).

## Enumeration helpers

- `cloud_songs_rich.py` — fresh rich inventory (artist/album/title/catalog).
- `album-id-probe.py <name-substring>` — library ALBUM enumeration
  (`/v1/me/library/albums`). Gotchas: pagination cursor is TOP-LEVEL `next`
  (NOT `links.next` — reading links gives pages=1 silently); limit=25 per
  page; the library had 2,136 albums — a page cap below ~90 stops the scan
  before reaching later albums (a TRON album sat at page ~61+).
- `cloud_edition_scan.py` / `album_tracks.py` / `check_gone.py` — scan and
  verify helpers.
- iTunes lookups need NO Apple auth: `https://itunes.apple.com/lookup?id=<id>&entity=song`
  (tracklist + track ids) and `/search?term=...&entity=album|song` — the
  first stop for verifying official tracklists before edition decisions.