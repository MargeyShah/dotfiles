# App-dev loop: plan stage + adversarial review

Design for the fleet's app-development loop: a better plan stage, adversarial
PR-style review with bounded convergence, worktree-isolated parallel lanes,
and doc consolidation. Research basis: four lanes (review mechanics,
plan-stage patterns, worktree/PR mechanics, app-repo doc audit) folded per
owner decisions 2026-12-17.

Standing preferences live in **`docs/opencode-appdev-constitution.md`** (the
plan stage always reads it). This doc is the loop rationale + decision record.

## Loop shape

```
intake → [routing] → PLAN stage → 1 human approval → BUILD (worktree lanes)
       → LOCAL review stage → bounded convergence → merge gate → curation
```

### Routing (hands-off entry)

- **trivial** → no plan, direct lane
- **bounded** → plan + auto-verify
- **risky/large** → plan + adversarial review + worktree lanes

Keyed on blast-radius markers the plan itself declares: tenancy, DB choice,
HA topology, workers, money, persistent state, destructive ops, security
boundaries. (BMAD Fast/Full + Kiro sizing precedent; deepwork activation rule.)

### Plan stage

1. Load the constitution (always) + per-project AGENTS.md/docs.
2. **grill-me clarify**: relentless structured interview; walk the decision
   tree; explore the code instead of asking when the code answers; recommended
   answer per question; natural termination at decision-tree exhaustion.
   **ASK-IF-UNSPECIFIED** on tenancy, SCIM/OIDC choice, stack deviations
   (constitution Art. 4/5) — never assume.
3. **Plan artifact**: acceptance criteria + evidence requirement + write scope
   per task; tasks sharing files never run in parallel (spec-coding.dev
   format). Form-factor matrix emitted (Art. 1).
4. **Conformance checklist** (mechanical, D10-shaped):
   - stack: import-scan boundary check, form-factor matrix present, toolchain
     pins current (verified against swift.org at plan time);
   - architecture: tenancy declared-or-asked, hierarchy, DB choice, compose
     HA story, observability/worker admin page, memory strategy;
   - process: artifact format, bounded rounds, one approval.
5. **ONE human approval at plan handoff** (approve-once-then-autonomous;
   plannotator/spec-coding/HITL pattern). After approval, deepwork autonomy
   runs.

### Build stage

- deepwork lanes in worktrees (existing substrate: `.slim/worktrees/<slug>/` +
  manifest + `omos/<slug>` branches); **lane = worktree = branch**.
- Disjoint write scopes agreed at dispatch; per-lane file ownership (worktrees
  skill).
- Project-local deps (Art. 5); scratch discipline (Art. 7): copy-don't-delete,
  lanes + top-level clean up scratch/build assets; subagent briefs state the
  cleanup obligation.
- **Build-cache hygiene (owner ruling 2026-12-18):** no build/cache artifact is
  left in the tree, **any language** — Python `__pycache__`/tool caches, node,
  rust `target/`, etc.; clean after every build. Python projects use **uv +
  pyproject.toml with cache-file generation disabled**. Sessions/subagents also
  clean their own `/tmp` footprint (scratch dir *and* direct writes) — `/tmp` is
  tmpfs and exhausts when left dirty. The per-lane obligation (clean after
  every build, report what was removed) is primary; `setup/cleanup/fleet-cleanup.sh`
  (daily cron, `setup/cron/margey`) is only the backstop — project `.scratch`
  >14d removed, regenerable build/cache dirs and home strays reported.
- **Base image (project requirement):** every project declares a base image —
  ecosystem (Rust/node/python/bun), tag scheme, builder (GHA workflow or
  local), pull/fallback behavior, and how the build consumes it
  (`FROM <base> AS builder` / cargo-chef deps layer); a missing base image is
  a plan gap. Two readings, both change-gated on dependency inputs (lockfile +
  toolchain file): the container-worker dep image
  `oc-worker-proj-<slug>:<dep-hash>` (`setup/opencode/container-worker/project-image.sh`,
  keyed to lockfile state, built once per hash), and per-project host-side
  docker base images tagged `<project>-<eco>-deps:<toolchain>-<lockhash>`.
- **Review-round serialization**: findings go back to the ORIGINAL lane in its
  own worktree; the orchestrator never writes into a lane branch mid-review
  (D13 generalization: branch isolation replaces lane scratch for file writes).
- **Platform build/debug guidance = the vendored openai-plugins skill layer**
  (owner decision 2026-20; mechanics + re-pin: docs/openai-plugins.md). The
  38 vendored skills (lock manifest = source of truth) cover: iOS/SwiftUI
  (ios-debugger-agent, ios-simulator-browser, ios-ettrace-performance,
  ios-memgraph-leaks, ios-app-intents, swiftui-liquid-glass,
  swiftui-performance-audit, swiftui-ui-patterns, swiftui-view-refactor);
  macOS (build-run-debug, appkit-interop, liquid-glass, packaging-notarization,
  signing-entitlements, swiftpm-macos, swiftui-patterns, telemetry,
  test-triage, view-refactor, window-management); web (frontend-app-builder,
  frontend-testing-debugging, react-best-practices, shadcn-best-practices,
  stripe-best-practices, supabase-best-practices); Expo (upgrading-expo,
  expo-deployment, expo-cicd-workflows, building-native-ui, expo-ui-swift-ui,
  expo-ui-jetpack-compose, expo-api-routes, native-data-fetching, expo-module,
  expo-dev-client, expo-tailwind-setup, use-dom). The loop docs carry fleet
  MECHANICS; the plan stage declares which platform skills apply; lanes load
  them as needed (progressive disclosure — descriptions only until matched).

### Build & test topology (server work / macOS target)

- **Orchestrator/cloud parity**: the shared fleet-work rules live in
  `dotfiles/.config/opencode/oh-my-opencode-slim/fleet-work-rules.md` and are
  appended to BOTH the root orchestrator and the MagnetAPI `cloud` loop via
  the `orchestrator_append.md` / `cloud_append.md` symlinks — single source,
  change once, both loops follow.
- **Orchestrator host (Pistachio/Linux)** does the work: planning, code
  review, mechanical gates, and all review tooling — installed as server
  dependencies (dotfiles `app_*`/`install_deps`) and run here. Review tools
  are NOT installed on the mac target.
- **macOS boxes (currently Pine; any host labeled macOS qualifies) are the
  native build/test/sim/sideload target**, reached via **opencode machines**
  (the machine-worker route, shell `workdir=pine:...`) — NOT raw `ssh` (raw
  SSH lacks login-keychain access; codesign then fails
  `errSecInternalComponent`). Pine handles both iOS (Xcode / simulator /
  devicectl) and Android native builds (Swift SDK for Android cross-compiles
  from macOS).
- **Simulator-first**: native verification runs in the Xcode simulator by
  default — no signing/keychain/device/unlock; hermetic `xcodebuild test`
  suite + `simctl` visual/e2e pass (the preferred e2e app-testing surface).
  The sim uses the Mac's network, so it reaches the LAN backend like a real
  device.
- **Real device** only when the behavior needs it (Keychain, real
  URLSession, APNs wake) — the sim never proves those. Requires an unlocked
  device + the machine-worker route for signing; `devicectl` install/launch;
  idb for UI automation (Apple-Silicon `--companion-path` gotcha).
- **Reference model**: a reference app's `docs/device-sideload.md` (build → sim test →
  sideload → idb → disk hygiene) is what the `ios-sideload` /
  mobile-device-loop skills fold in and generify: rsync mirror-sync of the
  iOS app only, xcodegen, team-ID = cert OU field (not the find-identity CN
  suffix), free-team 7-day provisioning expiry, Pine build-dir/xcresult
  cleanup.

### Review stage (LOCAL-first, no GitHub)

- **Mechanical pre-gates run BEFORE any model sees the diff** (mmcr preflight
  ordering — machine-verifies first, caught a 782-vs-662 count mismatch three
  review rounds missed): per-language linters/formatters, gitleaks (CLI, no
  license key), oasdiff (breaking API), zizmor/actionlint (workflows),
  dependency review, reviewdog diff-scoping (added/changed hunks only).
  Exit-code gates; severity-filtered failure (minor lint never blocks).
- **Charter-varying reviewer passes** (NOT judge panels — D10 + debate
  research: homogeneous-model debate is sycophantic, modal adoption up to
  85.5%). Each reviewer is a **clean-context, read-only** subagent seeing
  diff + plan + targeted repo queries only (no author conversation history;
  edit permissions denied), one lens (security / simplicity / architect /
  correctness / language-standards), each ending in a **self-refutation
  pass** ("try to refute each finding" — review-lens/security-review shape).
  **Vary the charter, not the judge.**
- **Risk-tiered depth**: full multi-lens review only for high-risk surfaces
  (Art. 6 markers); low-risk diffs get a single combined lens.
- **Severity vocabulary**: blocker / major / minor / nit / info (owner
  decision). Only blocker/major iterate; minor/nit batch into a nits report
  with owners (oacp protocol).
- **Round budget (anti-nitpick**, deepwork gate shape): default 2 rounds, hard
  cap 3; same-findings-twice = STUCK termination; `NO_ISSUES` terminal token;
  budget exhaustion emits a distinct ESCALATE status (never a silent pass) →
  owner.
- **Large-codebase context strategy** (codebase size never blocks review):
  diff-scoped LLM review (reviewdog added-lines) + targeted queries
  (ast-grep/grep/ctx_search for breadth checks like "every route's authz
  check") + repo-wide mechanical gates (scan everything regardless of diff
  size, zero LLM).
- **PR-Agent mechanics adapted as prompt text** (not the service — legacy
  direction, and locality rule): min-finding-confidence floor (drop
  sub-threshold findings before publishing), persistent finding state (re-state
  prior findings verbatim, don't re-raise reworded), coverage footer (honestly
  list files not reviewed).

### PR/branch lifecycle

- Feature branches push granularly to origin (convergence/backup); **squash
  commits when going into main**; feature-into-feature PRs squash too; old
  branches deleted on origin and local once done (owner decision).
- **No GitHub review comments ever** (Art. 9 locality); PR discussion is
  local. Commit messages + code comments carry zero business identifiers
  (global forbidden-terms gate pre-push).

### Merge gate

- Mechanical gates green + reviewer verdicts converged (`NO_ISSUES`, or
  budget-exhausted with the escalation resolved) + lane evidence attached +
  owner confirmation for push/merge (deliberate-push rule — never auto-push).

### Curation & drift

- The weekly `/reflect` sweep (existing automation) is extended with
  **per-app-doc drift detection**: a convention contradicting the
  constitution, or untouched while its app moved, gets flagged rather than
  left to rot. (This is the "let them drift" failure mode, fixed.)
- Promotion ladder per the self-learning/self-healing skills.

## Rejected (and why)

- **Judge panels / multi-agent debate / @oracle-as-critic** — correlated
  single-model errors + sycophantic conformity (D10; debate research).
- **Full spec-kit / BMAD / OpenSpec CLI frameworks** — conventions as skill
  text, not plugin code (D3 precedent); "overkill for small changes."
- **PR-Agent as a running service** — legacy direction, imports a
  codebase-to-maintain; imitate its prompt mechanics instead.
- **kodus-ai** — infra-heavy (web app + DB); goal is in-loop stages.
- **Per-platform release skills** (Android/MSIX/AppImage/notarization) —
  macOS packaging/notarization/signing guidance now lands via the vendored
  build-macos-apps skills (2026-20, docs/openai-plugins.md); Android/MSIX/
  AppImage remain deferred until an actual app repo needs shipping (lookup-
  table facts, cheap to defer).
- **GitHub review comments / SaaS reviewers** — locality rule (Art. 9).

## Tool extraction (from the app-repo audit)

- `responsive-audit.js` — generify (per-app view/route list as config);
  **validate before trust** (owner: don't assume the existing responsive
  matrix + audit is correct — validate it); dogfood: the new review
  workflow audits the audit tool + itself.
- e2e harness (`e2e.js` + `e2e_seed.py` skeleton; app flows stay per-app).
- justfile docker recipe block → fleet template; `doctor` preflight
  convention.
- the browser harness + owner hard rules (no synthetic REST,
  human-like input, rate discipline, fresh tabs, never launch browser).
- the engine-agnostic bot framework → GitHub template repo (owner-gated creation/push; already
  staged).
- deploy-from-dev-box pattern (stack-git-audit, derive-channel-scope).

## Docs standards & consolidation

- L4 audit map (`~/projects/<handle>`): 17 generalizable topics →
  constitution/skills; app-specific stays per-app (game design/question
  bank; platform adapters); duplicates deduped to fleet doc +
  3-line pointers.
- Per-project alignment: **the in-flight app WAITS** (lane in flight, owner decision);
  the other app proceeds (codemap sections deleted per owner decision);
  root bundles untouched (other session handles).
- **Tauri-dated override**: notify both apps' running sessions so
  they ticket migration work — the in-flight app deferred until its lane closes.
- Doc-audit tooling: steal lightweight mechanical tools only (markdownlint +
  link-check fit D10); consolidation itself is the L4 map + alignment lanes —
  no heavy framework (owner: "if not skip, don't want to overcomplicate").

## Decisions (owner-confirmed 2026-12-17)

- **D1**: mobile stack = Swift / Swift-SDK-for-Android / SwiftUI / Compose;
  Tauri dated; override propagates to both apps' sessions.
- **D2**: SCIM + OIDC both offered; plan asks per tenant; JIT fallback.
- **D3**: severity vocabulary = blocker/major/minor/nit/info.
- **D4**: reviewers never use GitHub; review/address/merge local; commits +
  code comments carry zero business identifiers (forbidden-terms gate).
- **D5**: feature branches granular push; squash into main; branches deleted
  when done.
- **D6**: agents auto-resolve review threads (moot locally — findings are
  addressed in-lane).
- **D7**: constitution = fleet doc under dotfiles (symlinked) + per-project
  override.
- **D8**: infra = docker compose only (composify); separate containers;
  workers embedded in backend.
- **D9**: Rust for everything possible; low idle overhead; worker-run admin
  page pattern.
- **D10**: codemaps never committed; gitignored; removed after PR changes.
- **D11**: the in-flight app's consolidation waits (lane in flight).
- **D12**: root bundles untouched (other session handles).
- **D13**: all review tooling local-only; no external AI; no code sent
  off-fleet.
- **D14**: data-loss safety — copy-don't-delete into scratch; lanes +
  top-level clean scratch/build assets; subagent briefs state cleanup.
- **D15**: project-local dependencies for every language.
- **D16**: ~/docker single-line comment rule; reasoning in the app repo,
  never compose/services.env.
- **D17**: build/test topology — orchestrator host (Linux server) does work +
  review (review tools = server deps, run here, never on the mac); macOS
  boxes (Pine) are the native build/test/sim/sideload target via opencode
  machines (machine-worker route, not raw ssh); simulator-first e2e, real
  device only for Keychain/entitlements/APNs; the reference app's
  `device-sideload.md` is the fold-in reference model.
- **2026-20 — openai/plugins vendoring** (owner-approved plan + D1–D4
  answers): 38 platform-guidance skills vendored from github.com/openai/
  plugins (docs/openai-plugins.md; script + lock: dotfiles/scripts/
  vendor-openai-plugins.{sh,lock}). Additive — every fleet skill stays; the
  appdev layer (this doc + the appdev-plan/appdev-review skills) carries
  fleet mechanics and defers platform build guidance to the vendored
  skills; flattened into the global skills/ tree; fix-codesign-error +
  test-macos-app converted to command shims; xcodebuildmcp = opt-in doc
  snippet only (shared config untouched).

## Open items

- Animations/motion reference examples (owner mentioned an online search —
  links TBD; default to impeccable motion conventions meanwhile).
- Doc-tier mechanism: principle settled (Tier 1 generic/GitHub-safe vs
  Tier 2 per-app/local — constitution Art. 7); the per-app choice
  (personal remote vs gitignored) is made at consolidation time.
- `responsive-audit.js` validation pass (dogfood the new workflow on it).
- Windows Android-build gap: element-win is never an Android build lane
  (Art. 1) — confirm no fleet box is expected to fill this.
- a per-app D4 push-sanitization residual (pre-existing, owner's call).
- Implementation sequencing: skills (plan-stage, PR-review, ci-guardrail,
  ios-sideload), tool extraction, per-project consolidation — gated flow,
  owner-directed.
