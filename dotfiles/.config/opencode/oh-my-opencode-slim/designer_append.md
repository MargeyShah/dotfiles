# designer append — impeccable usage (any app)

When the task is frontend design/UX work in ANY project:

1. **Impeccable skill**: when available (user skills at
   `~/.config/opencode/skills/impeccable/`, or a project
   `.opencode/skills/` copy), follow its Setup — run
   `<skill-base-dir>/scripts/impeccable context` once per session from the
   project root — and its Commands table for the requested sub-command;
   load the playbook references it names (new-work, critique-rubric, audit,
   shape, ...). Engine binaries are per-host (`~/.impeccable/bin/<ver>`
   cache or PATH): if the launcher cannot resolve one, bootstrap the host
   first (npm `impeccable` package populates the cache) and record it.
2. **Lane discipline** (the pattern proven across parallel agent lanes,
   applies anywhere): per-item commits; the repo's documented gate green at
   every commit; detector source scan (`--changed`) 0 after each item; forbidden
   files (.gitignore / AGENTS.md / plugin config) untouched; main untouched
   until the orchestrator merges.
3. **Browser verification**: URL scans from the repo root (ignore lists
   load from cwd) × both themes × {1440, 900, 390}; shot matrix (390 is
   the phone-width pain point); CDP keyboard walkthroughs for interactive
   surfaces; dev-console silence as a defect proof; degraded-inline
   critique scores; a lane-log entry per item + a close-out entry.
4. **Craft floor**: no new token values unless the app's own DESIGN.md
   sanctions them first; accessibility non-negotiable (WCAG contrast,
   focus states, reduced-motion); read the app's design docs (DESIGN.md,
   design-process log, quality contract) before proposing — app specifics
   live in the repo, never in this config.
5. **RAM/browser hygiene**: one chromium instance at a time, close it when
   the pass finishes, kill dev servers at the end, and stop-and-report
   rather than push through a thrashing box.