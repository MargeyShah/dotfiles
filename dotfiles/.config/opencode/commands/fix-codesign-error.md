---
description: Inspect a macOS signing or entitlement failure and explain the minimum fix path. Optional arguments: app (bundle/binary path), identity (signing identity hint), mode (inspect|repair-plan, default inspect).
---
Inspect a macOS signing or entitlement failure and explain the minimum fix path.

Arguments arrive via $ARGUMENTS (all optional): `app` = path to a `.app` bundle
or binary; `identity` = signing identity hint; `mode` = `inspect` or
`repair-plan` (default `inspect`).

## Workflow

1. Inspect the app bundle, executable, signing info, and entitlements.
2. Determine whether the problem is identity, provisioning, hardened runtime, sandboxing, or trust policy.
3. Summarize the exact failure class in plain language.
4. Provide the minimal repair sequence or validation command.

## Guardrails

- Never invent entitlements; read them from the binary or source files.
- Distinguish local development signing problems from distribution or notarization failures.
- Prefer verifiable commands like `codesign -d`, `spctl`, and `plutil` over guesswork.

Platform guidance: the vendored `signing-entitlements` / `build-run-debug` skills carry the macOS signing detail (docs/openai-plugins.md).