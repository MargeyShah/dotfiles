---
description: Run the smallest meaningful macOS test scope first and explain failures by category. Optional arguments: scheme, target, filter, configuration (Debug|Release, default Debug).
---
Run the smallest meaningful macOS test scope first and explain failures by category.

Arguments arrive via $ARGUMENTS (all optional): `scheme` = Xcode scheme name;
`target` = test target or product name; `filter` = test filter expression;
`configuration` = `Debug` or `Release` (default `Debug`).

## Workflow

1. Detect whether the repo uses `xcodebuild test` or `swift test`.
2. Prefer focused test execution when a target or filter is provided.
3. Classify failures as compile, assertion, crash, env/setup, or flake.
4. Summarize the top blocker and the narrowest sensible next step.

## Guardrails

- Avoid rerunning the full suite if a focused rerun is possible.
- Distinguish build failures from actual failing tests.
- Note when host app setup or simulator-only test assumptions leak into a macOS run.

Platform guidance: the vendored `test-triage` / `build-run-debug` skills carry the macOS test-loop detail (docs/openai-plugins.md).