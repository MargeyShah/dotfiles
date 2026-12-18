#!/usr/bin/env node
// e2e harness skeleton — fleet template (dotfiles/templates/e2e-skeleton).
//
// Boots an ISOLATED, throwaway server instance (config-supplied seed +
// boot command), then runs every flow module in the flows directory
// against it. App flows are OUT OF SCOPE here — they live per-app as flow
// modules (see flows/example-flow.js for the contract). The harness owns:
//
//   - hermetic boot: throwaway db/fixtures under a run dir, ambient env
//     overridden (auth/external-service knobs blanked), own process group
//     so teardown reaches wrapper-spawned children;
//   - per-flow isolation: a flow that throws is recorded as a failure,
//     the next flow still runs;
//   - evidence: every check prints ok/FAIL, the summary lists failures,
//     the process exits nonzero on any failure;
//   - never touches the live database.
//
// Usage:  node e2e.js [config.json]
//         config defaults to ./e2e-config.json (see e2e-config.example.json)
// Needs:  playwright + chromium (headless shell suffices) in the cwd's
//         node_modules.
const { chromium } = require('playwright');
const { spawn, execFileSync } = require('child_process');
const fs = require('fs');
const path = require('path');

const configPath =
  process.argv[2] || path.join(process.cwd(), 'e2e-config.json');
if (!fs.existsSync(configPath)) {
  console.error(`config not found: ${configPath} (copy e2e-config.example.json)`);
  process.exit(2);
}
const CFG = JSON.parse(fs.readFileSync(configPath, 'utf8'));
for (const key of ['server', 'port', 'flowsDir']) {
  if (!(key in CFG)) {
    console.error(`config missing required key: "${key}"`);
    process.exit(2);
  }
}
const HOST = CFG.host || '127.0.0.1';
const BASE = `http://${HOST}:${CFG.port}`;
const RUN = CFG.runDir || path.join('/tmp/opencode', 'e2e-run');
const VIEWPORT = CFG.viewport || { width: 1280, height: 800 };

const failures = [];
// Per-flow check recorder: ok prints immediately, FAIL accumulates.
function makeCheck(flowName) {
  return function check(name, ok, extra) {
    if (ok) {
      console.log(`  ok  [${flowName}] ${name}`);
    } else {
      failures.push(`[${flowName}] ${name}${extra ? ` (${extra})` : ''}`);
      console.log(`  FAIL [${flowName}] ${name}${extra ? ` (${extra})` : ''}`);
    }
  };
}
async function waitForServer(timeoutMs) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    try {
      const r = await fetch(BASE + (CFG.server.readyPath || '/'));
      if (r.ok) return true;
    } catch {
      /* not up yet */
    }
    await new Promise((r) => setTimeout(r, 300));
  }
  return false;
}
function loadFlows(dir) {
  const files = fs
    .readdirSync(dir)
    .filter((f) => f.endsWith('.js'))
    .sort();
  if (!files.length) {
    console.error(`no flow modules in ${dir} — app flows live per-app`);
    process.exit(2);
  }
  return files.map((f) => {
    const mod = require(path.join(dir, f));
    if (typeof mod.run !== 'function' || !mod.name) {
      console.error(`flow ${f} must export { name, run }`);
      process.exit(2);
    }
    return mod;
  });
}

async function main() {
  fs.rmSync(RUN, { recursive: true, force: true });
  fs.mkdirSync(RUN, { recursive: true });
  // 1. Seed: creates the throwaway fixtures (STABLE ids/slugs — flows
  //    reference them literally). The db path is appended as the last arg.
  if (CFG.server.seed) {
    execFileSync(
      CFG.server.seed[0],
      [...CFG.server.seed.slice(1), path.join(RUN, 'db')],
      { cwd: CFG.server.cwd || process.cwd(), stdio: 'inherit' }
    );
  }
  // 2. Boot the isolated server. bootEnv is merged over the ambient env —
  //    blank the auth/external-service knobs there to keep the run hermetic.
  const server = spawn(CFG.server.boot[0], CFG.server.boot.slice(1), {
    cwd: CFG.server.cwd || process.cwd(),
    stdio: ['ignore', 'pipe', 'pipe'],
    env: { ...process.env, ...(CFG.server.bootEnv || {}) },
    detached: true, // own process group: teardown reaches every child
  });
  const serverLog = { out: '', err: '' };
  server.stdout.on('data', (d) => (serverLog.out += d));
  server.stderr.on('data', (d) => (serverLog.err += d));

  const browser = await chromium.launch();
  try {
    if (!(await waitForServer(CFG.server.readyTimeoutMs ?? 40000))) {
      makeCheck('boot')('server boots', false);
      console.log((serverLog.err || serverLog.out).slice(-2000));
      return;
    }
    const ctx = await browser.newContext({ viewport: VIEWPORT });
    const page = await ctx.newPage();
    // Capture unexpected console/page errors per flow (a flow can opt out
    // by asserting on its own expected errors).
    const pageErrors = [];
    page.on('pageerror', (err) => pageErrors.push(err.message));

    for (const flow of loadFlows(path.resolve(CFG.flowsDir))) {
      console.log(`\n--- flow: ${flow.name} ---`);
      const check = makeCheck(flow.name);
      const before = pageErrors.length;
      try {
        await flow.run({ page, ctx, base: BASE, check, cfg: CFG });
      } catch (err) {
        check('flow completed without throwing', false, err.message.split('\n')[0]);
        console.log('--- server log tail ---');
        console.log((serverLog.err || serverLog.out).slice(-2000));
      }
      const fresh = pageErrors.slice(before);
      check(
        'no uncaught page errors',
        fresh.length === 0,
        fresh.slice(0, 3).join(' | ')
      );
    }
    await ctx.close();
  } finally {
    await browser.close();
    try {
      process.kill(-server.pid, 'SIGTERM'); // signal the whole group
    } catch {
      server.kill('SIGTERM');
    }
  }

  if (failures.length) {
    console.log(`\nE2E FAILED: ${failures.length}\n- ` + failures.join('\n- '));
    process.exit(1);
  }
  console.log('\nE2E PASSED');
}
main().catch((err) => {
  console.error(err);
  process.exit(1);
});