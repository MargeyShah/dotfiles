---
name: self-healing
description: "Runtime recovery: when a command, test, build, tool, env, or service fails mid-task, diagnose the root cause, patch, VERIFY by re-running the failing operation, then file a HEAL entry with proof. Cap 3 attempts, then abandon honestly. Pattern-Key recurrences feed promotion to executable checks."
---

# Self-healing

Active runtime recovery. When something breaks mid-task: **diagnose → patch →
verify → file**. Leave behind a reusable, verified artifact instead of a
swept-under-the-rug failure. The premise: verify before persist — a patch
isn't real until you've re-run the failing operation and watched it succeed.

Adapted for the fleet from pskoett-ai-skills' self-healing skill (MIT); the
ledger is `~/.scripts/docs/opencode-heals.md`, git is the store.

## The heal loop

```
failure observed
1. DIAGNOSE  capture context — command, error, env, what was attempted;
             grep the ledger for the Pattern-Key first (most heals are
             recurrences — increment Recurrence-Count, don't duplicate)
2. PATCH     write the fix — minimal, reversible; artifacts only when worth
             preserving
3. VERIFY    re-run the failing operation — must succeed; still failing:
             refine and retry, cap 3 attempts; uncrackable → file abandoned
4. FILE      append HEAL-YYYYMMDD-<3 random alphanumeric> to the heals
             ledger with proof
```

## Triggers

Any live failure during execution: commands/tests/builds/lint exiting
non-zero; missing tooling, dependency/lockfile mismatch, wrong runtime
version, venv/permission errors, port conflicts, dirty git state, missing
.env; a needed helper that doesn't exist yet; an external API/MCP tool that
errors or rate-limits; a flaky test. Detection signals: non-zero exits, stack
traces, the same operation failing twice with the same error, "I'll try a
different approach" (capture that as a heal), command/module not found,
permission denied, output that smells environmental rather than logical.

## Classify before retrying

- **Deterministic** — same input/call shape → same error. Do not retry
  unchanged; change the diagnosis or input materially first.
- **Transient** — rate limits, transport failures, timeouts with evidence of
  later success. Bounded backoff, reduce load; never fan out retries.
- **Shared-service/batch** — same normalized failure across different item
  IDs. Stop the batch, report the common dependency, pilot one changed request
  before resuming.

Normalize failure signatures (strip timestamps, request IDs, item IDs). If the
diagnosis can't support a classification, gather evidence — never invent tool
syntax or a success-shaped fallback.

## Verification — the load-bearing wall

What counts as proof:

| Failure shape | Verification |
|---|---|
| Tool/command/test/build/lint | re-run the original invocation; expect exit 0 / pass |
| Missing capability | invoke the helper end-to-end on a real input |
| Environment drift | re-run the operation that triggered the diagnosis |
| External workaround | re-run the failed call with the patch; expect a usable response |

Does NOT count: "looks right"; re-running a *different* command; suppressing
(`|| true`, `--ignore-errors`); skipping/deleting the failing test; passing
because the cache was warm.

Sandboxed/offline/CI-only failures: file `Status: pending-verify` with the
exact command the user/CI should run, the acceptance criteria, and a simulated
proof if constructible. `pending-verify` is honest; faking `verified` is the
failure mode this skill exists to prevent.

Escalation: attempt 1 — refine the patch or input materially (first diagnosis
is often wrong). Attempt 2 — step back, reconsider the diagnosis; stop on a
repeated deterministic signature unless the diagnosis changes. Attempt 3 —
stop; file `Status: abandoned` with what was tried; surface to the user. Don't
flail.

## HEAL entry format

Append to the heals ledger `~/.scripts/docs/opencode-heals.md` (per-host local
and gitignored — create it if missing; each entry is a `##`-headed block with
the fields below):

- `## [HEAL-YYYYMMDD-<3 random alphanumeric>] short_kebab_name` (the random
  suffix keeps IDs unique across hosts and sessions the same day)
- Logged (ISO-8601), Status (verified | pending-verify | abandoned), Trigger
  (tool-failure | missing-capability | env-issue | external-change | free-form),
  Area, Priority
- **Failure** — concrete: command, verbatim error lines (scrubbed of secret
  values/tokens before filing — the secrets audit covers heals; error text is
  a classic leak vector), exit codes, what was blocked.
- **Diagnosis** — the root cause actually verified during the heal, not a
  guess; why the obvious approach didn't work.
- **Fix** — the patch: verbatim commands/snippets, minimal, reversible.
  Destructive heals note explicitly what was destroyed; project-file diffs
  captured.
- **Verification** — what was run after the fix and what it returned. This is
  the proof.
- **Metadata** — Related Files, See Also (HEAL-/LRN- cross-links),
  `Pattern-Key` (stable lower.snake.case, reusable across projects —
  `env.lockfile_mismatch` good, `fixed_thing_tuesday` bad), Recurrence-Count,
  First-Seen / Last-Seen.

Artifacts are lazy: only when the heal generated something worth preserving.
A one-line fix needs no folder. If a generated script becomes load-bearing,
promote it to `scripts/`.

## Recurrence and promotion

Before filing: `grep "Pattern-Key: <key>" ~/.scripts/docs/opencode-heals.md`.
Found → increment Recurrence-Count, update Last-Seen, add a See Also link,
don't duplicate.

Promote when all hold: Recurrence-Count ≥3, across ≥2 distinct tasks, within a
30-day window, and the fix is generalizable. Add a **Handoff** block to the
entry and follow the constraint-first ladder:

1. **executable check** — lint rule, test, schema, script, just recipe,
   container step (preferred — mechanically enforced);
2. **instruction prose** — AGENTS.md/ledger note (when not mechanically
   enforceable);
3. **new skill** (last resort — only when prose+check don't cover it).

Gate governance (gate item 5): the stricter ladder governs anything recorded
on the **heal axis**; Kulaxyz's recurrence ≥3 governs the **note/skill
axis** — a fact-shaped tool-call command denied a skill on the note axis can
still earn one on the heal axis via the ladder. "Handoff" (pskoett's
capitalized term) maps to a fleet **handoff block**: a ledger entry consumed
by the `self-learning` curation sweep — not a deepwork progress file (the
lane-handoff mechanism).

Hand the promotion to the `self-learning` curation sweep. The HEAL stays for
traceability.

## Skill-review proposals

When a skill (including a fleet skill) contributed to the failure: surface the
affected skill path, evidence, dependency scope, the exact proposed edit, and
verification limits to the user — even on the first failure. Record a
`### Skill Review Proposal` in the HEAL with `Approval: pending` and
`Application: proposed`. Never edit, disable, retire, or remove skill files
without explicit approval of those scoped changes; a general request to fix
the current task is not permission to rewrite a skill. A verified task-local
recovery does not mark the proposal applied.

## Orchestrator lanes

Parallel lanes share one working tree, so the ledger is a **serialized write**:
lanes file entries into lane-scoped scratch (the disjoint-scope rule) and the
orchestrator merges them into the shared ledger at lane close — read-modify-write
from parallel lanes loses updates before git ever sees them. Solo sessions
append directly (random-suffixed ID, never rewriting other entries). A lane
that exhausts 3 attempts files `abandoned` and returns control rather than
flailing. Batch failures with one shared signature pilot one changed request
before resuming the batch.

## Anti-patterns

1. Logging without verifying (that's noisier self-improvement).
2. Healing the symptom, not the cause (skipped tests, `--retry`, swallowed
   errors).
3. Generating a new fix without searching existing Pattern-Keys first.
4. Inventing helpers the project already has (check scripts/, Makefile,
   justfile, package manifests first).
5. Scope creep — a heal is scoped to one failure; cleanup is a quality pass.
6. Empty artifact folders.
