# openai/plugins vendoring — platform build skills

The fleet vendors platform build/debug guidance from **github.com/openai/plugins**
into `dotfiles/.config/opencode/skills/`. Owner decision 2026-20 (approved plan
+ D1–D4 answers; loop-doc record: docs/opencode-appdev.md "Decisions"):
additive (every fleet skill stays), flattened into the global skills tree, two
upstream commands converted to shims, xcodebuildmcp opt-in only.

## What lands, what doesn't

Upstream packages are **Codex/ChatGPT runtime plugins**; only the skills
payload follows the Anthropic Agent Skills convention opencode discovers
natively (SKILL.md frontmatter + references/). The plugin shell is dropped:
`.codex-plugin/plugin.json`, plugin-level `agents/openai.yaml`, marketplace
metadata, `assets/`, `commands/*.md` (two exceptions below), `.mcp.json`
(→ opt-in snippet, below). Per-skill `agents/openai.yaml` files ride along
inside each skill dir (Codex UI metadata — inert in opencode; discovery keys
on SKILL.md).

| Package | Version at pin | Skills | Platform notes |
|---|---|---|---|
| build-ios-apps | 0.1.2 | 9 | macOS-only (Xcode/Simulator/Instruments; iOS 26 Liquid Glass) |
| build-macos-apps | 0.1.4 | 11 | macOS-only (Xcode/SwiftPM, codesign/notarization) |
| build-web-apps | 0.1.2 | 6 | mostly agnostic (browser/Node) |
| expo | 1.0.2 | 12 | Expo/React Native; EAS cloud at USE time |

38 skills total. The lock (`dotfiles/scripts/vendor-openai-plugins.lock`) is
the single source for the pinned SHA, per-package versions, and the
vendored-name manifest — this doc does not restate them (DRY).

## Vendor mechanics

- Script: `dotfiles/scripts/vendor-openai-plugins.sh` (bash). Default mode
  vendors the lock's pinned commit; `--repin` records current main HEAD as
  the new pin. Sparse clone (blob:none) of only the four packages' `skills/*`.
- Idempotent by contract: re-running with the same pin produces a
  byte-identical tree + lock (proven 2026-20, both runs rc=0, zero churn).
- The lock's `[vendored-skills]` list is the cleanup manifest: a re-run
  removes exactly those dirs before recopying — pre-existing fleet skills
  are never touched.
- Skip list: whole skill `expo/skills/codex-expo-run-actions`; single file
  `build-macos-apps/skills/build-run-debug/references/run-button-bootstrap.md`
  — Codex app Run-button wiring, no opencode equivalent.
- Sanitize ops (exact whole-line, unique-match asserted, abort-on-drift):
  the kept skills carried Codex-Run-button passages in prose (build-run-debug,
  swiftui-patterns — skipped-file cross-references that would dangle); two
  ops remove Codex runtime names from the ios-simulator-browser matching
  surface + body (the description is what agents see when deciding whether
  to load a skill); one op drops the Codex row from shadcn-best-practices/
  mcp.md's runtime-comparison table (the OpenCode row stays). Ops + rationale
  live in the script's `sanitize_vendored`; summaries in the lock
  `[sanitize]`. On a re-pin where an anchor moved, the script ABORTS before
  writing the lock — the abort is the hand-review trigger.
- Normalize pass (frontmatter → agentskills standard; `validate-skills.sh`
  is the enforcement surface): drops the top-level `version:` line where
  present (inert in opencode; not a standard field — the 10 expo skills
  carried one) and aligns frontmatter `name:` to the directory name (the
  standard requires dir==name — two skills differed upstream). Value-agnostic
  (version bumps tolerated), frontmatter-scoped (body code blocks can carry
  column-0 `name:`/`version:` lines — expo-deployment does), mode-preserving
  (GNU/BSD stat chain, fail-loud), vendored-set-only. Structural surprises
  (>1 version or !=1 name line in frontmatter) abort.
- The plan's contamination marker set (`environment.toml`, `\.codex`,
  `run-button`, `Run actions`) is zero across the vendored tree — the
  substantive residuals are sanitized ops, not accepted exceptions. A few
  body lines still mention Codex-app context in passing (git-backed
  features, "Inside Codex…" guidance); passing mentions are left as
  upstream — agents reading them have this doc + the loop docs for runtime
  context.

## Discovery + invocation (smoke-verified 2026-20)

Discovery keys on the skill **DIR name** (the skill id); the frontmatter
`name` is a display label only. Live smoke (pre-normalize): vendored dirs
copied into the live skills tree were registered by the running opencode
session immediately (registry refresh), ids present; two skills' upstream
display names differed from their dirs (`shadcn`, `supabase-postgres-best-
practices`) — the normalize pass (Vendor mechanics below) aligns name==dir
everywhere, so ids and display labels now coincide.

## Update policy

Upstream rolls on `main` — no semver tags, no releases, no changelog. Re-pin
deliberately (`--repin`), then review the diff: skill-count changes,
new/renamed skills, sanitize-op drift or a normalize structural surprise
(a script abort IS the review trigger), contamination greps re-run,
`validate-skills.sh` re-run (the standard is the enforcement surface). Doc-audit-same-commit (Art. 8): the
group map in docs/opencode-appdev.md "Build stage" is audited in the re-pin
commit.

## Attribution

- openai/plugins ships NO root LICENSE; per-package manifests declare MIT
  (build-ios-apps, build-macos-apps, build-web-apps, expo — all MIT).
- expo package carries its own LICENSE: The MIT License (MIT), Copyright
  (c) 2025-present 650 Industries, Inc. (aka Expo); upstream
  github.com/expo/skills.
- build-web-apps/skills/react-best-practices is vendored VERCEL content;
  its frontmatter keeps author: vercel (metadata block).

## xcodebuildmcp — opt-in (D4)

build-ios-apps ships `.mcp.json` → `npx -y xcodebuildmcp@latest mcp`
(simulator, UI-automation, debugging, logging workflows). macOS/Xcode-only —
NOT registered in the shared opencode.json (it would run npx on every
Linux/WSL host). Opt in for iOS work on a mac box (Pine) by adding to that
box's local opencode config:

```json
{
  "mcp": {
    "xcodebuildmcp": {
      "type": "local",
      "command": ["npx", "-y", "xcodebuildmcp@latest", "mcp"]
    }
  }
}
```

## Propagation + appdev layer

- Propagation is the existing skills/ machinery: managed force-takeover
  symlink (Linux fleet hosts, `managed_dotfile_links` in setup/lib.sh) +
  recursive copy (Windows hosts, `wsl_outbound_opencode`). The Windows copy
  runs on every WSL fleet host regardless of the RAM floor (files only, no
  processes — owner 2026-12-23 refinement; only the machine services are
  floor-gated). Verify per host after a re-pin
  (standing rule).
- The appdev loop defers platform guidance to these skills:
  docs/opencode-appdev.md (Build stage) carries the group map; the
  appdev-plan skill declares which apply at plan time; appdev-review cites
  them as review standards.
- Command shims converted from upstream (D3): `fix-codesign-error`,
  `test-macos-app` (dotfiles/.config/opencode/commands/). The two
  Codex-Run-only commands (build-and-run-macos-app, setup-codex-run-actions)
  were dropped — no opencode equivalent.

## Known quirks

- Extra frontmatter keys (version/license/metadata) are inert. Expo per-skill
  semvers can lag the package version (building-native-ui 1.0.1 vs package
  1.0.2 at pin).
- macOS-only skills are inert on Linux hosts (harmless guidance docs).
- Generic ids (telemetry, liquid-glass, view-refactor): a future upstream
  rename could collide with a fleet skill — the re-pin diff review catches
  it (the lock manifest is the collision check surface).