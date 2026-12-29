# Security-lens checklist — appdev-review

MASVS-derived security-lens checklist (Art. 6 baseline; MASVS categories in
parens), mobile-app flavored plus general web/API. Each item = **check** +
**how to verify**; targeted queries first (breadth), then read the hits.
Findings use the review-stage severity vocabulary; sub-floor findings drop.
Standards source: the `security-review` skill; high-risk surfaces (tenancy,
money, security boundaries, destructive ops) also pull in the
`security-expert` agent.

## 1. AuthN / AuthZ boundaries (MASVS-AUTH)

- Every route has an authz check; policy is fail-closed (default deny).
  Verify: enumerate route registrations vs authz middleware — a grep-shaped
  coverage check, not by reading: `grep -rn "router\.\(get\|post\|put\|patch\|delete\)" <app>` and confirm each hits an auth guard; ast-grep for handler
  defs lacking a preceding auth decorator/middleware.
- Tenant isolation: every query/worker/event scoped to the
  company → workspace hierarchy, actor-derived (Art. 4) — never from
  client-supplied ids alone. Verify: `grep -rn "workspace_id\|company_id" <app>` — every data-access call site derives the scope from the authenticated actor or an explicit cross-tenant grant; any query keyed only on a request parameter is a blocker.
- Cross-tenant leak checks: object fetch/update/delete re-checks ownership
  (no IDOR); list endpoints filter by actor scope. Verify: ast-grep/grep for
  `find_unique`/`get_by_id`-style calls on tenant-owned models without a
  scope predicate.
- Per-login token rotation; sessions expire; CSRF protection on cookie-auth
  mutations; bearer tokens never in localStorage/web storage; no secrets in
  plaintext env (Art. 6). Verify: grep token issuance at login; mutation
  routes carry CSRF checks or are token-auth only;
  `grep -rn "localStorage" <frontend>` for token handling; compose/env files
  use `*_FILE`/vault references only.

## 2. Secrets & output hygiene (MASVS-CRYPTO/STORAGE, Art. 7)

- No hardcoded secrets/keys/passwords in source, tests, fixtures, or docs.
  Verify: `gitleaks detect` (pre-gate) plus `grep -rniE "(api[_-]?key|secret|password|token)\s*[:=]\s*[\"'][A-Za-z0-9]" <app>`.
- No secrets/PII/business identifiers in logs, telemetry, analytics, crash
  reports, or network payloads; push payloads use a leak-safe allow-list
  (Art. 6/7). Verify: grep log/emit calls for whole-object dumps; run the
  global forbidden-terms gate over anything remote-bound.
- OIDC/SSO settings: DB overrides env, UI-managed, secret write-only (Art. 6).
  Verify: settings read endpoints never return secret values.

## 3. Injection classes (MASVS-MASTEF)

- SQL: parameterized queries only. Verify: `grep -rnE "(f\"|')\s*(SELECT|INSERT|UPDATE|DELETE)|\.raw\(|format!.*SELECT" <app>` — string-built SQL is a blocker.
- Command: no shell interpolation of user input. Verify: grep for
  `exec(`, `system(`, `subprocess` with shell=True / string args; ast-grep
  for command builders fed by request data.
- Template: autoescaping on; no `|safe`/`raw`/`innerHTML` on user content.
  Deserialization: no `pickle.loads`, `yaml.load` (unsafe), `unserialize`, or
  Java/`ObjectInputStream` on untrusted input. Verify: grep template sinks
  and the calls above; trace input provenance.

## 4. Insecure defaults & crypto (MASVS-CRYPTO/NETWORK)

- Modern TLS only; fleet post-quantum key-exchange conventions per the
  `fleet-crypto` skill: SSH `mlkem768x25519-sha256` (fallback
  `sntrup761x25519-sha512`); TLS hybrid groups `X25519MLKEM768`,
  `SecP256r1MLKEM768`, `SecP384r1MLKEM1024`. Verify: server/TLS config
  offers the hybrid groups; `openssl s_client -groups X25519MLKEM768` on the
  served endpoint negotiates.
- No weak crypto: no MD5/SHA1/DES/RC4/ECB for security purposes; randomness
  from a CSPRNG. Verify: `grep -rniE "md5|sha1\b|\bdes\b|rc4|math\.random|rand\(\)" <app>` in security-relevant contexts.
- Trusted-host checks (Art. 6): CORS not `*` with credentials; deep links
  and ATS restricted to expected schemes/hosts; debug mode off in release
  builds; verbose errors not exposed to clients. Verify: grep CORS config,
  `Info.plist`/manifest scheme declarations, and release build flags.

## 5. Dependency hygiene

- Lockfiles present, deps project-local (Art. 5/D15); no floating versions on
  security-relevant packages; new deps justified in the plan, no
  unmaintained/typosquat packages. Verify: pre-gate dependency review
  (osv-scanner/cargo audit/pip-audit per repo) — high/critical CVEs block;
  diff the manifest against the plan's declared deps.

## 6. Workflow / CI security (zizmor-style)

- Trigger scoping + concurrency cancellation per the `gha-ci` skill: no
  unfiltered `on: push:`, PR events carry `types:` filters and
  `cancel-in-progress: true`. Verify: `zizmor .github/workflows/` (pre-gate)
  + manual read of each trigger.
- Token permissions least-privilege: no broad `permissions: write-all`;
  each job scoped to what it touches. Verify: grep `permissions:` blocks.
- No script injection: `${{ }}` expressions never interpolated directly into
  `run:` blocks (pass via `env:`). Verify: grep `run:` lines containing `${{`.

## 7. Worker privilege boundaries (Art. 2/6)

- Workers inherit tenant scoping: a worker task carries the actor/tenant
  context and every DB/event side effect stays inside it. Verify: trace one
  worker end-to-end (queue payload → handler → queries) and confirm the
  scope predicate survives.
- Worker admin page (runs, logs, success/failure, schedule) exposes no
  secrets, no cross-tenant data, and sits behind the same authz as the app.
  Verify: grep admin-page routes for auth middleware + response payloads for
  secret fields.
- Outbound calls from workers use scoped credentials; no admin token reachable
  from a low-privilege worker.

## 8. Mobile-specific (MASVS-PLATFORM/RESILIENCE)

- Keychain usage: secrets/tokens in Keychain with appropriate
  accessibility (`kSecAttrAccessibleWhenUnlockedThisDeviceOnly` or stricter);
  never UserDefaults/plaintext plist for secrets. Verify: `grep -rn "UserDefaults" <ios>` for token/secret writes; Keychain calls checked for
  accessibility class.
- Certificates & provisioning: no signing certs/keys/profiles committed;
  team IDs handled as config, never as secrets in repo. Verify: `git ls-files | grep -iE "\.(p12|pfx|mobileprovision|keystore|jks)$"` returns nothing;
  pre-gate gitleaks covers key material.
- Sideloaded-build provenance: sideload builds carry identifiable
  provisioning + bundle-ID discipline; free-team 7-day expiry accounted for;
  a sideloaded build never talks to production with elevated trust. Verify:
  build config separates dev/sideload/prod signing + endpoints.
- Sim-vs-device trust boundary: simulator results never prove Keychain, real
  URLSession, or APNs behavior (D17) — review marks those paths as
  device-verification-required in the coverage footer; real-device runs use
  the machine-worker route, never raw ssh.
- Android: exported components minimal; `android:exported="true"` without a
  permission is a finding; no PII in Logcat. Verify: grep manifests for
  `exported` and log calls.

## Reviewer discipline

- Breadth checks are mechanical grep/ast-grep queries across the repo, not
  reading; every finding ends the self-refutation pass (refuted ones drop);
  the coverage footer honestly lists files in the diff not reviewed.
