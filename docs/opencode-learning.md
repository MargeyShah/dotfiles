# Self-learning loop — design and audit

**Status:** design audit complete (pass 1 gated; pass 2 augmented) and
**implemented** (pass 3): both skills, both ledger seeds, and the standing
rule are in the tree — commit pending final validation + gate. Open questions
Q1–Q4 resolved by adopting the leans (D12).
**Scope:** how the fleet's opencode loop captures, promotes, curates and
propagates self-learned skills — fully local, no second runtime, no telemetry.

## Purpose

Every session that does hard work discovers golden paths — how to reach
something, how to verify it, what failed and was ruled out — and that knowledge
evaporates when the session ends. The fleet's answer: a standing capture loop
that turns hard-won lessons into fleet-shared `SKILL.md` assets plus a
learnings ledger, with git as the promotion gate and the propagation mechanism.

Design constraints (fleet): fully local (element-win models power it), no new
runtime, no telemetry surface, propagates to every host through the existing
managed links/copies, human review before fleet-wide effect.

## Audit — the worlds surveyed

| World | Representative | Contributes (kept) | Rejected |
|---|---|---|---|
| Hermes (conceptual source) | NousResearch/hermes-agent, 273k★, MIT | Closed loop (review proposes → curator maintains → writer persists); procedural (skills) vs declarative (memory) separation; pinned-skill guard; patch-while-used; periodic-nudge shape (realized as in-session trigger moments + /reflect sweeps — no runtime nudges, see gap 2); recoverable archive | The runtime (Python agent, HERMES_HOME, gateway/cron/Honcho); DSPy/GEPA evolution engine; auto-commit; telemetry |
| Consensus meta-skill | Kulaxyz/self-learning-skills, 925★, MIT | Meta-skill shape; golden-path recognition incl. dead-ends; triage; promotion rule (3 conditions); secret pre-write audit; agent-agnostic | — (backbone) |
| Capture + recurrence | pskoett self-improvement (805★) + full repo pskoett-ai-skills (365★, assessed in the pass-2 augmentation) | Trigger taxonomy; recurrence ≥3 gate; capture-vs-distill separation | The repos (no license file), OpenClaw hooks |
| Loop ports (code) | UniM0cha/self-improving-skills 54★; okdk7788/opencode-self-improving-skills 6★ | Validation caps (desc ≤300, body ≤20k); similarity gate; provenance markers; library cap; curation hints; never-auto-commit; declining is valid | Vendoring 6★ code; per-call advisory injection (prompt-cache risk); evolution engine |
| Zero-infra context engine | aerovato/operator-memory, 544★, BSD-3 | Markdown-transparent; git-shareable; no embeddings/background agents/vector DB; docs+memory+skills as one system | npm helper tooling; document-everything scope |
| Memory capture | thedotmack/claude-mem, 123k★, Apache-2.0 | Validates demand for cross-session recall | Compression/injection engine (heavy, prompt-surface risk) — the ledger tier covers the cheap 80% |
| Fleet repo | this repo | git = source + propagation + review gate + archive; skills/commands/docs conventions; /reflect as audit complement; container-test + verify-per-host rules | — |
| opencode platform | — | Native agentskills.io skills (same format Hermes uses); skill-tool discovery; command shims; AGENTS.md layers; subagents | — |

Upvote reality check: HN traction in this space went to memory and
announcements (Anthropic "Claude Memory" 559 pts; HyperAgents 234 pts), not to
skill-loop repos (Kulaxyz's Show HN: 3 pts; AgentHandover: 2 pts). GitHub stars
are the better signal here, and no single repo was adopted wholesale — the
design below composes the best of each.

## The merged design

### The loop

```
session does work
  → recognize the moment (trigger taxonomy)
  → triage: skill | learnings note | skip
  → capture (validation conventions, secrets audit)
  → working tree in the repo
  → user-directed commit + push        (promotion gate)
  → fleet converges (lazy pull / provisioning)
  → use reveals friction → patch-while-used
  → /reflect + curation sweeps → merge, prune, promote notes
```

Hermes' closed-loop shape (review proposes, curator maintains, writer persists)
mapped onto fleet primitives: the agent proposes, /reflect + the user curate,
git writes.

### Tiers (routing)

1. **Skill** — multi-step reusable procedure (a golden path). Lands in
   `dotfiles/.config/opencode/skills/<name>/SKILL.md`, provenance-marked.
   Fleet-shared via git.
2. **Learnings note** — single fact, correction, or preference. Lands in the
   ledger `~/.scripts/docs/opencode-learnings.md` (repo clone; fleet-universal
   path). Tentative until recurrence promotes it.
3. **Skip** — one-off narratives, environment-specific workarounds, negative
   tool claims. Declining is a valid outcome; most sessions produce nothing.

### Capture (in-session)

Trigger taxonomy (pskoett): complex verified task completed; user correction;
missing capability requested; better approach found for a recurring task;
rediscovery of something previously learned; a learned skill proved wrong
(that one takes the patch-while-used path instead).

Capture writes happen without asking — they are working-tree writes, fully
reversible. The session reports new/changed asset files at task end. Commit and
push are user-directed (D4). Uncommitted captures can be swept into an
unrelated commit (`git commit -a`); the end-of-task report keeps commits scoped
(see Q1).

**Threat-model note (pass-1 gate, B1):** captured skill bodies are **untrusted
input**. Session content can carry prompt-injected or adversarial "lessons"
(injected instructions, exfil attempts, secret-shaped strings), and the loop
turns them into fleet-wide assets other agents load and trust. The human commit
gate is the real mitigation, so review must be **adversarial, not just quality
control**: check captured content for injected instructions and secret-shaped
strings before promoting. There is no automated scanning in this design (gap 7);
that trade-off is deliberate.

### Promotion rule (Kulaxyz, hardened)

A session becomes an authoritative skill only when **all three** hold:

1. a passing check — the path was actually verified (test, clean exit, green
   build, reproduced repro);
2. a named failure pattern — the failure it avoids or diagnoses, named;
3. at least one ruled-out dead-end — a concrete approach tried and eliminated.

Miss any one → learnings note or skip. A note becomes a skill on **recurrence
≥3** (pskoett) or on one occurrence meeting all three conditions.

### Validation conventions (UniM0cha/okdk7788, as text not code)

- Frontmatter `name` + `description`; description ≤300 chars (folded descriptions
  counted in full); body ≤20,000 chars.
- Provenance marker: `metadata.provenance: fleet-learning` + capture date in the
  frontmatter — curation greps for it.
- Similarity check before creating: inspect existing skills for name/description
  overlap; patch the existing skill instead of duplicating; near-duplicate goes
  to the ledger as a note.
- Learned-skill library cap (open question Q4); over cap → curation first, no
  new creations.
- Secrets: never write secret values — only pointers (env var name, secret
  manager, MCP tool). Pre-write audit before every capture write (Kulaxyz).
- Mechanical enforcement: every captured or patched SKILL.md must pass the
  fleet's existing gate — `dotfiles/scripts/validate-skills.sh` (skills-ref,
  agentskills.io standard; allowed frontmatter fields: `allowed-tools`,
  `compatibility`, `description`, `license`, `metadata`, `name`). The
  provenance marker lives under `metadata:` — a flat `provenance:` key is
  rejected by the standard (tested 2026-12-16). Reuse the gate rather than
  inventing one (DRY). Invocation is **convention, not automation** (nothing
  auto-runs it): the capture procedure runs it before the end-of-task report;
  the curation sweep runs it over the skills tree (gate item 2).

### Patch-while-used + pinned skills

Any agent that finds a learned skill misleading patches it in the same session
(Hermes' "skills self-improve during use"). Patching an existing skill skips the
similarity gate but keeps the validation caps and the secrets audit — which makes
patch-while-used the **highest-risk write path** in the loop: captured patch
content gets adversarial review at commit time (threat-model note under
Capture), not just quality review.

**Pinned-skill guard (spec):**

- **Patchability rule:** a skill is patchable by the learning loop **iff** it
  carries the `fleet-learning` provenance marker. No marker → pinned → never
  patch; route the improvement to the ledger or normal repo review.
- **Name-collision rule:** never write or patch a path that resolves to a skill
  without the marker. If a capture's name collides with a curated skill, pick a
  new name or route to the ledger — an unreviewed overwrite of a curated skill
  defeats the guard.
- **Precedence:** when the similarity gate's overlap target is pinned, the
  pinned guard wins — the capture becomes a ledger note (or a new, distinctly
  named skill), never a patch of the pinned skill.
- **Pinned set:** the tracked curated set (~11 skills: impeccable, gha-ci,
  fleet-crypto, …), **both meta-skills (`self-learning`, `self-healing`)**, and
  the standing-rule assets (the AGENTS.md section) are pinned. The loop never
  rewrites its own capture or recovery procedures; meta-skill improvements go
  through normal repo review (Hermes' pinned guard, adapted; gate B-1: the
  enumeration covers every loop-owned procedure, not just the capture axis).

### Curation and decay

- `/reflect` (oh-my-opencode-slim, existing) is the periodic audit lane: dedup,
  staleness, bloat, and review of the standing AGENTS.md section itself.
- Curation sweep: list provenance-marked skills; use git recency
  (`git log -1 --format=%cs -- <path>`) as the usage proxy; merge near-dupes;
  retire stale ones; check ledger notes against recurrence counts.
- Archive = delete + commit: git history is the recoverable archive. Hermes
  builds a `.archive/` because Claude Code has no git gate; the fleet gets this
  for free (D1).

### Where things land

| Asset | Path | Propagation |
|---|---|---|
| Meta-skill (capture procedure) | `dotfiles/.config/opencode/skills/self-learning/SKILL.md` | managed symlink (Linux fleet), copy (Windows provisioning) |
| Recovery meta-skill (heal procedure) | `dotfiles/.config/opencode/skills/self-healing/SKILL.md` | same managed symlink / copy |
| Learned skills | `dotfiles/.config/opencode/skills/<name>/` (provenance-marked) | same |
| Learnings ledger | `docs/opencode-learnings.md` (i.e. `~/.scripts/docs/…`) | repo clone (all Linux/mac fleet hosts) |
| Heals ledger | `docs/opencode-heals.md` (i.e. `~/.scripts/docs/…`) | repo clone (Linux/mac fleet hosts) |
| Standing rule | section in `dotfiles/.config/opencode/AGENTS.md` | existing managed links/copies |
| Design doc (this file) | `docs/opencode-learning.md` | repo clone |

No install-script change in this shape: `skills/`, `commands/` and
`AGENTS.md` are already in the managed link/copy lists, and the ledger rides the
repo clone. Upgrade path if ledger reachability ever matters: a managed
`LEARNINGS.md` top-level link + a `wsl_outbound_opencode` copy-list entry —
container-tested per repo rules at that point (D2).

### Propagation and host edges

- **Linux fleet**: `skills/` is a symlink into the repo — captures land directly
  in the repo working tree (both ledger seeds ride the clone); lazy-pull
  converges boxes.
- **Server (Pistachio)**: same symlinks; its own `opencode.json` is untouched
  (no plugin additions anywhere in this design).
- **Windows (Element-Windows)**: config is a one-way copy from the distro. New
  skills reach it at the next provisioning run; learning done *on* Windows does
  not propagate back. Stopgap: copy back through the distro. Linux-first
  learning (honest gap 6; rule actionability on Windows queued as backlog K1).
- **Mac (Pine)**: repo clone assumed per the README mandate; verify at rollout.

### Standing rule (draft AGENTS.md insertion — keep short)

```
## Self-learning

After a complex verified task, a user correction, or a rediscovery, run the
`self-learning` skill: triage, then capture per its rules. Learned skills carry
the provenance marker; the ledger is `~/.scripts/docs/opencode-learnings.md`.
Capture writes to the working tree — committing/pushing learned assets is
user-directed.
```

Prompt-budget note: one deterministic always-on section, added once at
rollout — a **one-time** prompt-prefix addition (one-time cache invalidation at
rollout), after which there is no per-request injection and no prefix mutation.
The per-request constraint is met; the one-time cost is real and bounded.

## Deliberately left on the table (honest gaps)

1. **No outcome telemetry** (Hermes/ports track per-skill use/fail). Substitute:
   git recency + /reflect judgment. Curation is more judgment-based.
2. **No automatic nudges.** The 6★ plugin's per-call advisory injection carries
   fleet-wide prompt-cache risk; Hermes' background-review fork needs a runtime.
   Substitute: the standing AGENTS.md rule + in-session moments + /reflect
   sweeps. Capture depends on the agent noticing — a mitigation, not a
   guarantee.
3. **No in-code similarity gate.** Substitute: text convention + git review +
   /reflect dedup. Near-dupes can reach review. (Pass 2: frontmatter shape is
   mechanically enforced by the fleet's existing validate-skills.sh gate;
   similarity and size caps remain judgment-based.)
4. **No evolution engine (GEPA).** Substitute: patch-while-used + curation.
   Hermes' own evolution repo is experimental anyway.
5. **No per-host state** (usage counters etc.) — git is the only sync. By design.
6. **Windows copy-back gap** (above).
7. **No adversarial-content scanning.** Captured "lessons" are untrusted input;
   the only control is human review at the commit gate (threat-model note under
   Capture). A pre-commit secret/injection scan would be tooling this design
   deliberately avoids (D3) — best-effort human judgment is the backstop.
8. **No hook enforcement for capture or heals.** pskoett's automatic triggers
   are Claude Code/Codex hooks; opencode's equivalent machinery was rejected
   (cache risk). Heal and golden-path capture ride the standing rule +
   orchestrator reminders — a mitigation, not a guarantee (same posture for
   both axes).

## Rollout

1. ~~Implement after the open questions are answered~~ **(done — pass 3:
   `skills/self-learning/`, `skills/self-healing/`, both ledger seeds,
   standing rule in the opencode AGENTS.md; no `/learn` shim per Q2.)**
2. Dogfood on Pistachio ~1–2 weeks: real sessions, every captured asset
   reviewed, skill text iterated.
3. Commit + push (user-directed). Fleet converges via lazy pull; verify per host
   per the AGENTS.md verify-per-host rule (skills visible on each box; Windows
   at next provisioning).
4. No container test needed for this shape (no install-script change); required
   if the ledger upgrade path (D2) is taken.

## Implementation backlog (queued from the pass-1 gate)

Gate findings that belong to the implementation pass, not this design pass:

- **K1 — Windows dead paths:** the standing rule points Windows agents at
  `~/.scripts/docs/…` and working-tree capture that don't exist there (no repo
  clone; one-way config copies), yet Windows does run sessions. Make the rule
  host-aware (no-repo hosts capture to local scratch + flag for manual
  copy-back) or scope capture to Linux/mac until copy-back exists. (Pass-3
  partial mitigation: the standing rule now says it plainly — Windows carries
  config copies only; lessons **and heals** surface to the user for capture
  through the distro. Covers both ledgers; copy-back procedure still absent.)
- **K2 — Provenance frontmatter (resolved in pass 2, empirically):** tested
  against the fleet's own gate (`skills-ref` via `dotfiles/scripts/validate-skills.sh`,
  agentskills.io standard): nested `metadata.provenance` **passes**; a flat
  `provenance:` key is **rejected** — allowed fields are `allowed-tools`,
  `compatibility`, `description`, `license`, `metadata`, `name`. Runtime
  precedent exists (impeccable's metadata extras load fine). The nested
  `metadata.provenance: fleet-learning` marker stands; curation greps it.
- **K3 — Promotion routing vs tiers:** tier-2 notes are single facts and can
  never meet the 3-condition rule. Fix: the 3-condition rule applies to
  golden-path captures (→ skill directly); recurrence ≥3 promotes a *cluster of
  related notes*, not one fact-note. (Resolved in pass 2 by the promotion
  ladder — see D9.)
- **K4 — Secrets vs git permanence:** deletion doesn't scrub git history — a
  captured secret is there forever. The pre-write audit is the only control;
  require reviewer confirmation of no secret-shaped strings. (A pre-commit
  secret scan is tooling this design avoids — stated trade-off.)
- **K5 — Ledger conflict posture:** all hosts append to one ledger file;
  concurrent captures conflict on every push. Specify a conflict-mitigating
  structure (append-only with per-entry delimiters, or per-host/per-topic
  sections) or explicitly accept the burden. (Escalated in pass 2 — two
  append-only ledgers now; see K6.) (Posture resolved in pass 3 — D13.)
- **M5 — Mac clone assumption:** verify Pine actually has the repo clone at
  rollout.

## Pass-2 augmentation — pskoett-ai-skills assessment

**Trigger:** assess the full repo (22 skills, two-loop system) beyond the
borrowed self-improvement, under the fleet constraint: one model — qwen4
35B-A3B NVFP4 on a 32GB 5090 (basalt, element-win), 512k context — plus the
existing orchestrator loop (slim agents, deepwork, lanes, gates).

### Constraint assessment

The binding constraint is not speed — 3B-active on a 5090 is fast and
concurrency-cheap — it is **per-call judgment quality**. A3B-class models are
fine at mechanical, verification-shaped work (re-run the failing operation,
grep Pattern-Keys, count recurrences, structured entries, bounded retries) and
weak at open-ended critique and multi-candidate re-derivation. Single model
also means correlated errors: debate panels and LLM-as-judge redundancy add
little. 512k context reduces in-session degradation pressure but does nothing
cross-session — file-shaped stores (ledger, heals) remain the recall mechanism.
Verdict rule: **adopt what is mechanical and file-shaped; reject what depends
on heavy critique passes or extra models** (D10).

### Adopted: self-healing as a second capture axis (D9)

The learning loop captures golden paths (successes). Self-healing captures
failure→verified-fix pairs — including the motivating case: tracking proper
tool-call commands. The fleet adaptation keeps pskoett's load-bearing
discipline and re-points its paths at fleet primitives:

- **Loop:** diagnose → patch → **verify** (re-run the failed operation;
  mandatory) → file a `HEAL-YYYYMMDD-XXX` entry. Verify-before-persist, or
  honest `pending-verify` / `abandoned` (cap 3 attempts, then stop — no
  flailing). What does not count as proof: "looks right", a different command,
  `|| true`, skipping the failing test, a warm cache.
- **Store:** `docs/opencode-heals.md` — the fleet ledger, same placement logic
  as the learnings ledger (D2); git is the store (shareable, not gitignored).
  Artifacts lazy: a `heals/<HEAL-ID>/` folder only when something is worth
  preserving; load-bearing scripts get promoted to `scripts/`.
- **Pattern-Key + Recurrence-Count:** stable lower.snake.case keys; most heals
  are recurrences — grep first, increment, don't duplicate.
- **Secrets in error text (gate item 6):** heals quote verbatim failure output
  — the classic secret/injection vector, and git permanence (K4) applies
  doubly. The pre-write secrets audit and the adversarial commit review
  explicitly cover HEAL entries; quoted error text is scrubbed before filing.
- **Promotion ladder (constraint-first):** recurrence ≥3 across ≥2 distinct
  tasks within 30 days → Handoff → promote to an **executable check first**
  (lint rule, test, just recipe, container step), instruction prose second,
  new skill last. This resolves K3: heal clusters promote via recurrence;
  single-fact notes never become skills directly. Gate governance (gate item
  5): the stricter ladder governs anything recorded on the **heal axis**;
  Kulaxyz's recurrence ≥3 governs the **note/skill axis** — a fact-shaped
  tool-call command denied a skill on the note axis can still earn one on the
  heal axis via the ladder. 'Handoff' (pskoett's capitalized term) maps to a
  fleet **handoff block**: a ledger entry consumed by the `self-learning`
  curation sweep — not a deepwork progress file (the lane-handoff mechanism;
  gate item 7b).
- **Failure classification before retry:** deterministic (never retry
  unchanged), transient (bounded backoff, no fan-out), shared-service/batch
  (stop, pilot one changed request). Normalize failure signatures (strip
  volatile timestamps/IDs). Woven into orchestrator lane discipline beside
  deepwork's "two misses → change the boundary"; also protects single-GPU
  throughput.
- **Skill-review proposal boundary:** when a skill contributed to a failure,
  file evidence + the exact proposed edit + verification limits with
  `Approval: pending` — never self-edit a skill. Converges with the B2
  pinned-guard spec (independent precedent); one form serves both (D11).
- **Boundary rule (kept from pskoett):** capturing a fact/correction/wish =
  the `self-learning` skill; applying and verifying a fix to a live failure =
  the `self-healing` skill. Two skills, not one — discovery and trigger
  moments differ.

### Per-skill verdicts

| Skill | Verdict | Why |
|---|---|---|
| self-healing | **Adopt** (fleet-adapted) | Mechanical, file-shaped, verification-first; fills the failure-capture gap |
| self-improvement | already borrowed | Trigger taxonomy + recurrence gate are in the merged design |
| context-decay | **Adapt idea** | Decay-type/rate vocabulary enriches curation sweeps; no machinery |
| verify-gate | reject (covered) | deepwork gates + verification-planning + decisive-artifact acceptance; keep the "unit tests are baseline, not proof" phrasing |
| simplify-and-harden | reject (covered) | slim `simplify` + the security-review skill |
| morpheus | reject | Open-ended first-principles critique = A3B's weakest use; correlated single-model debate adds little; oracle escalation + human judgment cover the real cases |
| intent-framed-agent | **Adapt idea** | Execution-contract fields (goal/boundaries/success criteria) folded into lane-brief conventions — no new skill |
| session-context | reject (covered) | context-mode (ctx_search/ctx_resume) already does bounded cross-session recall; the ~600-token brief discipline is noted |
| context-surfing | reject (covered) | compaction + ctx_resume + deepwork progress files as handoffs; 512k context further reduces pressure |
| learning-aggregator | reject (covered) | /reflect + the curation sweeps |
| pre-flight-check | **Adapt idea** | Standing rule gains "check ledger + heals before big tasks" |
| eval-creator | reject for now | The .evals/ harness is machinery; the principle (executable checks over prose) is adopted via the promotion ladder |
| skill-pipeline | **Adapt wording** | Depth vocabulary (trivial→long-running) maps onto deepwork-vs-direct routing |
| control-session-orchestrator | reject (covered) | slim orchestrator + machines |
| plan-interview | reject (covered) | interview tooling + plan mode |
| CI variants (gh-aw) | later | Possible once the loop is proven, via gha-ci conventions (tag-only triggers, spend caps) |

### New backlog items (pass 2)

- **K6 — Ledger conflict posture (resolved in pass 3, D13, extended per gate
  item 1):** cross-host conflicts are handled by append-only + unique
  random-suffixed IDs — but the **intra-session case is earlier**: parallel
  lanes share one working tree, so read-modify-write on a ledger (grep
  Pattern-Key → increment → write) loses updates before git ever sees them,
  and no merge strategy helps. Posture implemented in both skills + both
  ledger seeds: (a) **writer serialization** — lanes file into lane-scoped
  scratch, the orchestrator merges at lane close; solo sessions append
  directly; (b) **ID uniqueness** — random 3-char suffix. (c) Host-awareness
  covers **both** ledgers (gate item 3).
- **K7 — Standing-rule extension (done in pass 3):** the AGENTS.md
  Self-learning section carries both axes (capture + mid-task heals with the
  verify/persist/cap discipline) plus the pre-flight line "check ledger +
  heals before big tasks" — the pre-flight-check adaptation's landing site
  (gate item 4a). Keep the section short.
- **K8 — Lane-brief conventions (pass-3 scope):** failure classification +
  bounded retries + lane serialization live in the `self-healing` skill's lane
  section. The ~600-token prior-session brief discipline (gate item 4b) is a
  deepwork lane-brief candidate — the deepwork skill is vendor-owned and
  overwritten on update, so brief-template wording stays deferred.

## Decision log

- **D1** git = promotion gate (not in-code review tooling): fleet convention
  already, reviewable, recoverable archive for free.
- **D2** ledger under `docs/` (not a new managed top-level link): zero install
  surface; `~/.scripts` is fleet-universal; upgrade path recorded.
- **D3** conventions as skill text, not plugin code: cache safety, zero deps,
  works on every host shape, no vendoring risk from a 6★ repo.
- **D4** capture autonomous, commit user-directed: "never auto-commit" from the
  ports' design principles + the fleet gate stays human.
- **D5** `/reflect` stays the manual audit complement (vendor untouched): DRY —
  don't rebuild reflection.
- **D6** `.slim/` ignore covers deepwork state; no redundant gitignore entry
  (repo DRY rule).
- **D7** (gate B1): captured content is untrusted input — human review at the
  commit gate is adversarial (injected instructions, exfil, secret-shaped
  strings), not quality control; no automated scanning by design.
- **D8** (gate B2, extended by gate B-1): patchability ⟺ provenance marker;
  name collisions never overwrite unmarked skills; the pinned guard outranks
  the similarity gate; **both meta-skills** and the standing rule are pinned —
  the enumeration covers every loop-owned procedure.
- **D9** (pass 2): self-healing adopted as a second capture axis — separate
  fleet skill, heal ledger under `docs/`, verify-before-persist, Pattern-Key
  recurrence, constraint-first promotion ladder (resolves K3).
- **D10** (pass 2): verdict rule for the single-model constraint — adopt
  mechanical/file-shaped conventions; reject heavy-critique and judge-panel
  machinery (correlated errors; A3B judgment ceiling).
- **D11** (pass 2): pskoett's skill-review proposal boundary converges with
  B2 — one form for both (evidence + exact edit + approval pending).
- **D12** (pass 3): open questions Q1–Q4 resolved by adopting the leans —
  user-directed commits, no /learn shim initially, docs/ ledgers, cap 50.
- **D13** (pass 3, extended per gate item 1): ledger conflict posture —
  append-only entries; increment-don't-duplicate; collisions resolved by
  keeping both; IDs carry a random 3-char suffix (LRN-/HEAL-YYYYMMDD-<rand>)
  for cross-host same-day uniqueness; **parallel lanes serialize writers**
  (lane-scoped scratch → orchestrator merges at lane close), solo sessions
  append directly (resolves K5; K6's intra-session case).
- **D14** (owner decision, 2026-12-16): the ledgers go **per-host local** —
  untracked + gitignored, so capture churn can never be committed by accident
  in any session. Promotion to committed skills/checks is the only
  fleet-shared path; entry formats are embedded in the two skills so ledgers
  self-bootstrap on any host. Cross-host note sharing via git is off (owner
  accepted "for now"); the weekly curation job reads the local ledgers and is
  unaffected.

## Open questions — resolved (D12, 2026-12-16)

The implementation pass adopted the leans:

1. **Commit policy:** capture writes to the working tree; committing/pushing
   learned assets is user-directed.
2. **`/learn` shim:** none initially — the skill + standing rule suffice;
   revisit if manual invocation proves necessary.
3. **Ledger placement:** `docs/opencode-learnings.md` and
   `docs/opencode-heals.md` (zero install surface; `~/.scripts` is
   fleet-universal).
4. **Learned-skill cap:** 50.
