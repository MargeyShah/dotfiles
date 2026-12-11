# setup/emudeck/

## Responsibility
Cross-device EmuDeck save sharing: every emulator's save data physically lives
under `<Emulation>/saves/<emu>` on a NAS shared between Windows and Linux, so
any machine reads/writes the same files and EmuDeck cloud saves back them all
up. Shared game installs (RPCS3 `dev_hdd0`, Vita3K `ux0/app`) live under
`<Emulation>/storage/<emu>`.

## Design
- **Data-driven engine**: `emudeck-crossdevice-saves.sh` is a generic
  enforcer; all per-emulator knowledge lives in `emulators.conf` (one
  `emu|target_rel|from_paths|config_edits|options[|storage_*]` line per
  emulator — adding an emulator = adding a line, nothing hardcoded).
- **Hook persistence**: `emudeck_crossdevice_saves()` (lib.sh:2466) symlinks
  the engine + conf into `~/.config/EmuDeck/custom_scripts/`, so EmuDeck's own
  Setup re-runs the current layout after every update (it never rewrites
  custom_scripts/). Skips cleanly until EmuDeck has configured its Emulation
  root.
- **Docs as entry points**: `README.md` is the start-here (asks which OS you
  start from — the two sides are asymmetric: SMB vs NFS mounts, symlink vs
  config-key mechanisms); `emudeck-linux.md` / `emudeck-windows.md` are the
  per-OS references; `emudeck.md` the full explanation.

## Contents
- `emudeck-crossdevice-saves.sh` — Linux engine (merge newest-wins, archive
  with `win_priority`, config-key enforcement with backups).
- `emulators.conf` — emulator definitions (eden/citron, dolphin, cemu, Vita3K,
  ppsspp, rpcs3, retroarch, pcsx2, mgba, duckstation, melonds, shadps4, xenia).
- `emudeck-windows-fix.ps1` — patches Windows EmuDeck launcher errors
  (pattern-based, version-reported-not-broken).
- `emudeck-windows-check.ps1` — Windows-side verification/mapping helper.

## Flow
Bazzite path: `install_gaming_extras` (after `ujust get-emudeck install`) →
`emudeck_crossdevice_saves` → symlink hook + `bash engine`. Windows side is
manual per the docs.

## Integration
Consumer: lib.sh §11 (Bazzite gaming extras); docs referenced by README.md.