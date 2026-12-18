---
name: ios-sideload
description: >-
  Use when building, testing, or sideloading an iOS app on a fleet macOS box
  through the opencode machines route (never raw ssh). Sim-first; real device
  only when the behavior needs it. Triggers: "iOS build", "simulator test",
  "sideload to device", "xcodebuild", "run app on iPhone", "idb automation".
---

# iOS build / test / sim / sideload loop

Native iOS verification runs on a fleet **macOS box**; planning, code review,
and mechanical gates stay on the **Linux server** host. This is the
build → test → sim → sideload loop, generified from a reference app's
`docs/device-sideload.md` (Tier-2 — read it by path at runtime; never copy its
business identifiers into GitHub-bound content).

## Topology — server works, macOS builds

- The Linux orchestrator host does the work: planning, review, gates. Review
  tooling is installed here, NOT on the mac target.
- The macOS box is the **build/test/sim/sideload target**, reached via the
  **opencode machines route** — shell `workdir=<mac-host>:...` (any host
  labeled macOS qualifies; Pine is the current one).
- **NEVER raw `ssh <mac-host>`** for signing work: a raw SSH session has no
  login-keychain access, so every CodeSign task fails `errSecInternalComponent`.
  The machine-worker context has the keychain. Sim work needs no signing, so it
  is immune either way.

## Simulator first (the default)

Native verification defaults to the Xcode simulator — **no signing, no
keychain, no device, no unlock**:

- Hermetic suite: `xcodebuild test -project <App>.xcodeproj -scheme <scheme>
  -destination 'platform=iOS Simulator,id=<UDID>' -derivedDataPath build-sim`.
  Fakes only, no backend.
- Visual/e2e pass (the preferred e2e surface): `xcrun simctl boot|install|
  launch` + `xcrun simctl io <UDID> screenshot <file>`.
- The sim uses the Mac's network, so it reaches a LAN backend like a real
  device on the home LAN.

## Real device — only when the behavior needs it

The sim **never** proves Keychain, real URLSession, or APNs wake. Go to a
physical device only for those:

- Requires an **unlocked** device (launch blocks otherwise) + the machines
  route for signing.
- Build/sign: `xcodebuild ... -destination "platform=iOS,id=<UDID>"
  -allowProvisioningUpdates -derivedDataPath build`.
- Install/launch: `xcrun devicectl device install app --device <UDID> <App>.app`
  then `xcrun devicectl device process launch --device <UDID> <bundle-id>`.
- UI automation: **idb** — `list-targets`, `connect <udid>`, `ui tap x y`,
  `ui text "..."`, `screenshot`, `install`, `launch <bundle-id>`. Taps are in
  POINTS; after `ui text` the keyboard opens and shifts buttons up — tap the
  new position or dismiss the keyboard first.
  - **Apple Silicon gotcha:** idb defaults the companion to the Intel path
    `/usr/local/bin/idb_companion` and dies `FileNotFoundError` — pass
    `--companion-path /opt/homebrew/bin/idb_companion` on EVERY invocation.

## Provisioning facts

- **Team ID = the certificate's OU field**, NOT the `find-identity` CN suffix
  (they differ; pinning the CN suffix yields "No Account for Team"). Read it
  back from a created profile: `security cms -D -i <profile> | plutil
  -extract TeamIdentifier.0 raw -`.
- **Free personal team = 7-day provisioning expiry** — re-run build + install
  weekly (the re-provision is automatic).

## Build hygiene

- **rsync mirror-sync of the iOS app sources ONLY** (never anything else to the
  mac): `rsync -az --delete --exclude='*.xcodeproj' --exclude='build/' ...
  <ios-app-dir>/ <mac-host>:<mirror-dir>/`.
- **xcodegen** generates the project on the mac (`xcodegen generate`); it never
  touches the committed `Info.plist`.
- **Clean the mac after runs**: `rm -rf build build-sim` plus any `*.xcresult`
  kept only to inspect a failure. Sim data you created: `xcrun simctl erase|
  delete <UDID>` (never the user's other sims). Keep the small idb venv +
  companion.

## Android note

The Swift SDK for Android **cross-compiles from macOS or Linux hosts** — a Windows box
is never an Android build lane.
