#!/usr/bin/env node
// Generified responsive audit — fleet template (dotfiles/templates/responsive-audit).
//
// Boots an isolated, throwaway server instance (per config), walks EVERY
// configured route across EVERY configured viewport, and gates each page on
// five measured checks:
//
//   1. overflow — zero horizontal document overflow
//      (documentElement.scrollWidth <= clientWidth)
//   2. controls — every visible control's bounding box lies inside the
//      viewport, or inside a scrollable ancestor that actually scrolls
//      (reachable, never clipped); primary controls also must not overlap
//      each other
//   3. tables  — wide tables scroll inside the configured wrapping scroller
//      instead of breaking the page (a table with no wrapping scroller must
//      fit the viewport)
//   4. forms   — every form has a submit control; labels and controls never
//      overlap each other
//   5. touch   — phone-class viewports (width <= phoneMaxWidth): primary
//      actions (button, a.btn, input[type=submit]) are >= touchMinPx x
//      touchMinPx CSS px (default 44 — see VALIDATION.md)
//
// Plus: optional open/close interaction checks on phone-class viewports,
// uncaught-page-error capture on every load, a screenshot per page (and
// per interaction state), a PASS/FAIL table, and a nonzero exit on any
// failure. Never touches the live database — the server runs on a
// throwaway instance (config-supplied seed + env).
//
// Usage:   node responsive-audit.js [config.json] [--smoke]
//          config defaults to ./audit-config.json (see audit-config.example.json)
//          --smoke audits only the first `smokeViewports` viewports
// Needs:   playwright + chromium (headless shell suffices) in the cwd's
//          node_modules.
const { chromium } = require('playwright');
const { spawn, execFileSync } = require('child_process');
const fs = require('fs');
const path = require('path');

// ---- config -------------------------------------------------------------
const args = process.argv.slice(2);
const smoke = args.includes('--smoke');
const configPath =
  args.find((a) => !a.startsWith('--')) || path.join(process.cwd(), 'audit-config.json');
if (!fs.existsSync(configPath)) {
  console.error(`config not found: ${configPath} (copy audit-config.example.json)`);
  process.exit(2);
}
const CFG = JSON.parse(fs.readFileSync(configPath, 'utf8'));
for (const key of ['server', 'port', 'viewports', 'routes']) {
  if (!(key in CFG)) {
    console.error(`config missing required key: "${key}"`);
    process.exit(2);
  }
}
const HOST = CFG.host || '127.0.0.1';
const BASE = `http://${HOST}:${CFG.port}`;
const RUN = CFG.runDir || path.join('/tmp/opencode', 'responsive-audit-run');
const SHOTS = CFG.shotsDir || path.join('/tmp/opencode', 'shots', 'responsive-audit');
const PHONE_MAX_W = CFG.phoneMaxWidth ?? 700; // phone-class: touch gate applies
const TOUCH_MIN = CFG.touchMinPx ?? 44; // fleet default; config-overridable
const WRAP_SEL = CFG.tableWrapSelector || null; // wrapping scroller class, optional
const OFFCANVAS = CFG.offcanvas || null; // {container, openState} — closed off-canvas UI
const IGNORE = Array.isArray(CFG.ignore) ? CFG.ignore : []; // selectors excluded from the audit

const failures = [];
let screenshotCount = 0;
let pageErrors = 0;
function check(scope, name, ok, extra) {
  if (!ok) {
    failures.push(`${scope} ${name}${extra ? ` — ${extra}` : ''}`);
    return false;
  }
  return true;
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
// ---------------------------------------------------------------------------
// The in-page audit. Runs inside page.evaluate — must be self-contained.
// ---------------------------------------------------------------------------
function auditInPage(cfg) {
  const VW = cfg.vw;
  const out = {
    overflow: 0,
    overflowFail: false,
    controls: [],
    tables: [],
    forms: [],
    overlaps: [],
    touch: [],
    counts: {},
  };
  const doc = document.documentElement;
  out.overflow = doc.scrollWidth - doc.clientWidth;
  out.overflowFail = out.overflow > 0;
  // Closed off-canvas UI (e.g. a mobile drawer toggled by a checkbox) is
  // intentionally off-screen until opened — verified separately via the
  // config's interaction checks, never counted as clipped.
  const offEl = cfg.offcanvas && cfg.offcanvas.openState
    ? document.querySelector(cfg.offcanvas.openState)
    : null;
  const offcanvasOff =
    !!cfg.offcanvas && VW < cfg.phoneMax && (!offEl || !offEl.checked);
  function visible(el) {
    const r = el.getBoundingClientRect();
    if (r.width < 1 || r.height < 1) return false; // display:none / [hidden] / dialog
    if (parseFloat(getComputedStyle(el).opacity) === 0) return false;
    for (const sel of cfg.ignore) {
      if (el.matches(sel)) return false;
    }
    if (
      offcanvasOff &&
      cfg.offcanvas.container &&
      el.closest(cfg.offcanvas.container)
    )
      return false;
    return true;
  }
  function label(el) {
    let s = el.tagName.toLowerCase();
    if (typeof el.className === 'string' && el.className.trim()) {
      s += '.' + el.className.trim().split(/\s+/).slice(0, 3).join('.');
    }
    const nm =
      el.getAttribute('name') ||
      el.getAttribute('aria-label') ||
      (el.textContent || '').trim().replace(/\s+/g, ' ').slice(0, 24);
    if (nm) s += ` [${nm}]`;
    return s;
  }
  // First ancestor that actually scrolls horizontally and can reach the
  // element; null when a clipping (hidden/clip) ancestor blocks it first.
  function scroller(el) {
    for (let p = el.parentElement; p; p = p.parentElement) {
      const ox = getComputedStyle(p).overflowX;
      if (ox === 'hidden' || ox === 'clip') return null;
      if (
        (ox === 'auto' || ox === 'scroll') &&
        p.scrollWidth > p.clientWidth + 1
      ) {
        return p;
      }
    }
    return null;
  }
  function hReachable(el, r) {
    if (r.left >= -1 && r.right <= VW + 1) return true;
    return !!scroller(el);
  }
  // Geometric overlap that is NOT plain DOM nesting (a control wrapped by a
  // link is intentional; a label painted over its input is a defect).
  function domRelated(a, b) {
    return a.contains(b) || b.contains(a);
  }
  // ---- check 2: controls inside the viewport (or a real scroller) ----
  const CTRL = 'a, button, input, select, textarea, label';
  const ctrls = Array.from(document.querySelectorAll(CTRL)).filter(visible);
  out.counts.controls = ctrls.length;
  for (const el of ctrls) {
    const r = el.getBoundingClientRect();
    if (!hReachable(el, r)) {
      out.controls.push({
        el: label(el),
        left: Math.round(r.left),
        right: Math.round(r.right),
      });
    }
  }
  // ---- check 2b: primary controls must not overlap ----
  const PRIM =
    'button, a.btn, a[href], select, textarea,' +
    ' input[type="text"], input[type="password"], input[type="number"],' +
    ' input[type="file"], input[type="range"], input[type="submit"],' +
    ' input[type="search"]';
  const prims = Array.from(document.querySelectorAll(PRIM)).filter(visible);
  const contains = (x, y) =>
    x.left <= y.left + 0.5 &&
    x.right >= y.right - 0.5 &&
    x.top <= y.top + 0.5 &&
    x.bottom >= y.bottom - 0.5;
  for (let i = 0; i < prims.length; i++) {
    const a = prims[i].getBoundingClientRect();
    for (let j = i + 1; j < prims.length; j++) {
      const b = prims[j].getBoundingClientRect();
      const ow = Math.min(a.right, b.right) - Math.max(a.left, b.left);
      const oh = Math.min(a.bottom, b.bottom) - Math.max(a.top, b.top);
      if (ow > 2 && oh > 2 && !domRelated(prims[i], prims[j])) {
        out.overlaps.push({
          a: label(prims[i]),
          b: label(prims[j]),
          ow: Math.round(ow),
          oh: Math.round(oh),
        });
      }
    }
  }
  // ---- check 3: wide tables scroll inside their wrapping scroller ----
  const tables = Array.from(document.querySelectorAll('table')).filter(visible);
  out.counts.tables = tables.length;
  for (const t of tables) {
    const wrap = cfg.wrapSelector ? t.closest(cfg.wrapSelector) : null;
    if (!wrap) {
      const r = t.getBoundingClientRect();
      if (r.width > VW + 1) {
        out.tables.push({
          el: 'table without a wrapping scroller',
          width: Math.round(r.width),
          vw: VW,
        });
      }
      continue;
    }
    const ox = getComputedStyle(wrap).overflowX;
    const scrolls = ox === 'auto' || ox === 'scroll';
    if (wrap.scrollWidth > wrap.clientWidth + 1 && !scrolls) {
      out.tables.push({
        el: 'table wider than its wrapper, wrapper does not scroll',
        scrollWidth: wrap.scrollWidth,
        clientWidth: wrap.clientWidth,
        overflowX: ox,
      });
    }
  }
  // ---- check 4: forms — submit present, labels/controls not overlapping.
  const forms = Array.from(document.querySelectorAll('form')).filter(visible);
  out.counts.forms = forms.length;
  for (const f of forms) {
    const bound = f.id
      ? document.querySelector(`button[form="${f.id}"], input[form="${f.id}"]`)
      : null;
    const submit =
      f.querySelector('button[type="submit"], input[type="submit"], button:not([type])') ||
      bound;
    if (!submit) out.forms.push({ el: label(f), issue: 'no submit control' });
    const items = Array.from(
      f.querySelectorAll('label, input, select, textarea')
    ).filter(visible);
    for (let i = 0; i < items.length; i++) {
      const a = items[i].getBoundingClientRect();
      for (let j = i + 1; j < items.length; j++) {
        const b = items[j].getBoundingClientRect();
        const ow = Math.min(a.right, b.right) - Math.max(a.left, b.left);
        const oh = Math.min(a.bottom, b.bottom) - Math.max(a.top, b.top);
        if (ow > 2 && oh > 2 && !domRelated(items[i], items[j])) {
          out.forms.push({
            el: label(f),
            issue: 'overlap',
            a: label(items[i]),
            b: label(items[j]),
            ow: Math.round(ow),
            oh: Math.round(oh),
          });
        }
      }
    }
  }
  // ---- check 5: touch targets on phone-class viewports ----
  // Measured on the layout box (offsetWidth/Height), not the transformed
  // rect: entrance animations can transiently shrink the visual box, but a
  // tap target is a layout property.
  if (cfg.phone) {
    const acts = Array.from(
      document.querySelectorAll('button, a.btn, input[type="submit"]')
    ).filter(visible);
    out.counts.touchActions = acts.length;
    for (const el of acts) {
      if (el.offsetWidth < cfg.touchMin || el.offsetHeight < cfg.touchMin) {
        out.touch.push({
          el: label(el),
          w: el.offsetWidth,
          h: el.offsetHeight,
        });
      }
    }
  }
  return out;
}
// Compact, deduplicated rendering of a check's findings for the detail list.
function agg(list, fmt) {
  const byKey = new Map();
  for (const f of list) {
    const k = fmt(f);
    byKey.set(k, (byKey.get(k) || 0) + 1);
  }
  return Array.from(byKey.entries()).map(([k, n]) => (n > 1 ? `${k} ×${n}` : k));
}
function fmtControl(f) {
  return `${f.el} x=[${f.left},${f.right}] outside viewport`;
}
function fmtOverlap(f) {
  return `${f.a} ∩ ${f.b} (${f.ow}×${f.oh}px)`;
}
function fmtTable(f) {
  return f.el + (f.width ? ` w=${f.width} > vw=${f.vw}` : '');
}
function fmtForm(f) {
  return f.issue === 'overlap'
    ? `${f.el}: ${f.a} ∩ ${f.b} (${f.ow}×${f.oh}px)`
    : `${f.el}: ${f.issue}`;
}
function fmtTouch(f) {
  return `${f.el} ${f.w}×${f.h} < ${TOUCH_MIN}×${TOUCH_MIN}`;
}
async function shot(page, slug) {
  await page.screenshot({ path: path.join(SHOTS, `${slug}.png`), fullPage: true });
  screenshotCount += 1;
}
// One readable PASS/FAIL row per page audit.
function printRow(labelText, r, phone) {
  const cells = [
    ['overflow', !r.overflowFail, `${r.overflow}px`],
    [
      'controls',
      r.controls.length === 0 && r.overlaps.length === 0,
      agg(r.controls, fmtControl).concat(agg(r.overlaps, fmtOverlap)).join('; '),
    ],
    ['tables', r.tables.length === 0, agg(r.tables, fmtTable).join('; ')],
    ['forms', r.forms.length === 0, agg(r.forms, fmtForm).join('; ')],
  ];
  if (phone) {
    cells.push(['touch', r.touch.length === 0, agg(r.touch, fmtTouch).join('; ')]);
  }
  const pad = (s, n) => String(s).padEnd(n);
  console.log(
    '  ' +
      pad(labelText, 26) +
      cells.map(([n, ok]) => pad(ok ? `${n} PASS` : `${n} FAIL`, 15)).join('')
  );
  for (const [n, ok, detail] of cells) {
    if (!ok && detail) console.log(`      ↳ ${n}: ${detail}`);
  }
}
function auditPage(scope, page, vp, view) {
  const w = vp[1];
  const phone = w <= PHONE_MAX_W;
  return page
    .evaluate(auditInPage, {
      vw: w,
      phone,
      touchMin: TOUCH_MIN,
      phoneMax: PHONE_MAX_W,
      ignore: IGNORE,
      wrapSelector: WRAP_SEL,
      offcanvas: OFFCANVAS,
    })
    .then((r) => {
      printRow(view.label, r, phone);
      check(scope, 'overflow', !r.overflowFail, `${r.overflow}px`);
      check(
        scope,
        'controls',
        r.controls.length === 0 && r.overlaps.length === 0,
        agg(r.controls, fmtControl).concat(agg(r.overlaps, fmtOverlap)).join('; ')
      );
      check(scope, 'tables', r.tables.length === 0, agg(r.tables, fmtTable).join('; '));
      check(scope, 'forms', r.forms.length === 0, agg(r.forms, fmtForm).join('; '));
      if (phone) {
        check(scope, 'touch', r.touch.length === 0, agg(r.touch, fmtTouch).join('; '));
      }
      return r;
    });
}
async function auditView(page, vp, view) {
  const scope = `${vp[0]} ${view.label}`;
  await page.goto(BASE + view.path, { waitUntil: 'load' });
  await page.waitForTimeout(view.settleMs ?? 250);
  // Optional declarative pre-steps: click a control that reveals the state
  // under audit (e.g. starting an interactive view), then wait for its
  // settled selector. Routes that need real multi-step flows belong in the
  // e2e suite, not here.
  if (view.preClick) {
    await page.click(view.preClick);
    if (view.waitFor) await page.waitForSelector(view.waitFor, { timeout: 8000 });
    await page.waitForTimeout(view.settleMs ?? 250);
  }
  const r = await auditPage(scope, page, vp, view);
  await shot(page, `${view.slug}-${vp[1]}x${vp[2]}`);
  return r;
}
async function main() {
  fs.rmSync(RUN, { recursive: true, force: true });
  fs.rmSync(SHOTS, { recursive: true, force: true });
  fs.mkdirSync(RUN, { recursive: true });
  fs.mkdirSync(SHOTS, { recursive: true });
  // Optional seed step: creates the throwaway fixtures (stable ids/slugs the
  // config's routes reference). The db path is appended as the last arg.
  if (CFG.server.seed) {
    execFileSync(CFG.server.seed[0], [...CFG.server.seed.slice(1), path.join(RUN, 'db')], {
      cwd: CFG.server.cwd || process.cwd(),
      stdio: 'inherit',
    });
  }
  const server = spawn(CFG.server.boot[0], CFG.server.boot.slice(1), {
    cwd: CFG.server.cwd || process.cwd(),
    stdio: ['ignore', 'pipe', 'pipe'],
    env: { ...process.env, ...(CFG.server.bootEnv || {}) },
    // own process group so teardown reaches every child (killing the
    // wrapper alone can leave the server holding the port)
    detached: true,
  });
  const serverLog = { out: '', err: '' };
  server.stdout.on('data', (d) => (serverLog.out += d));
  server.stderr.on('data', (d) => (serverLog.err += d));
  const VPS = smoke
    ? CFG.viewports.slice(0, CFG.smokeViewports ?? 2)
    : CFG.viewports;
  let viewCount = CFG.routes.length;
  const browser = await chromium.launch();
  try {
    if (!(await waitForServer(CFG.server.readyTimeoutMs ?? 40000))) {
      check('server', 'boots', false);
      console.log((serverLog.err || serverLog.out).slice(-2000));
      return;
    }
    console.log('');
    console.log(
      `RESPONSIVE MATRIX AUDIT — ${VPS.length} viewport${VPS.length === 1 ? '' : 's'} × ${viewCount} views`
    );
    console.log(
      `checks: overflow | controls(+overlap) | tables | forms | touch (phone-class ≤${PHONE_MAX_W}px, ≥${TOUCH_MIN}×${TOUCH_MIN}px)`
    );
    console.log('');
    for (const vp of VPS) {
      const [name, w, h, cls, note] = vp;
      const phone = w <= PHONE_MAX_W;
      const ctx = await browser.newContext({
        viewport: { width: w, height: h },
        deviceScaleFactor: 1,
      });
      const page = await ctx.newPage();
      page.on('pageerror', (err) => {
        pageErrors += 1;
        check(`${name}`, `uncaught page error on ${page.url()}`, false, err.message);
      });
      console.log(`── ${w}×${h}  ${cls || ''} ${note || ''} ${phone ? '· phone-class' : ''}`);
      for (const view of CFG.routes) {
        await auditView(page, vp, view);
      }
      // ---- interaction extras (phone-class): open each configured panel,
      // audit the opened state, verify it fits, close it again.
      const interactions = Array.isArray(CFG.interactions) ? CFG.interactions : [];
      if (phone && interactions.length) {
        for (const ix of interactions) {
          const scope = `${name} interaction ${ix.name}`;
          try {
            await page.goto(BASE + (ix.route || CFG.routes[0].path), {
              waitUntil: 'load',
            });
            await page.waitForTimeout(200);
            const trigger = page.locator(ix.trigger);
            if ((await trigger.count()) === 0) {
              check(scope, 'open', false, `no trigger matching ${ix.trigger}`);
              continue;
            }
            await trigger.click();
            await page.waitForTimeout(200);
            const box = await page.locator(ix.panel).boundingBox();
            let ok = !!box && box.x >= -1 && box.x + box.width <= w + 1;
            let detail = ok
              ? ''
              : box
                ? `box x=${box.x} w=${box.width}`
                : `no box for ${ix.panel}`;
            if (ok) {
              const r = await auditPage(scope, page, vp, { label: `${ix.name} open` });
              ok =
                r.controls.length === 0 &&
                r.overlaps.length === 0 &&
                r.touch.length === 0;
              if (!ok) {
                detail = agg(r.controls, fmtControl)
                  .concat(agg(r.overlaps, fmtOverlap))
                  .concat(agg(r.touch, fmtTouch))
                  .join('; ');
              }
            }
            check(scope, 'open', ok, detail);
            await shot(page, `interact-${name}-${w}x${h}-${ix.name}`);
            if (ix.close === 'escape') {
              await page.keyboard.press('Escape');
            } else if (ix.close && ix.close.scrim) {
              await page.locator(ix.close.scrim).click({ position: { x: w - 8, y: h - 8 } });
            }
            await page.waitForTimeout(120);
          } catch (err) {
            check(scope, 'interaction', false, err.message.split('\n')[0]);
          }
        }
      }
      await ctx.close();
    }
  } finally {
    await browser.close();
    try {
      process.kill(-server.pid, 'SIGTERM'); // signal the whole group
    } catch {
      server.kill('SIGTERM');
    }
  }
  // ---- evidence summary ----
  const pageAudits = VPS.length * viewCount;
  console.log('');
  console.log('-----------------------------------------------');
  console.log(`viewports: ${VPS.length}   views: ${viewCount}   page audits: ${pageAudits}`);
  console.log(`screenshots: ${screenshotCount} in ${SHOTS}`);
  console.log(`uncaught page errors: ${pageErrors}`);
  if (failures.length) {
    console.log(`\nFAILURES (${failures.length}):`);
    for (const f of failures) console.log('  FAIL ' + f);
    console.log('\nRESPONSIVE AUDIT FAILED');
    process.exit(1);
  }
  console.log('\nRESPONSIVE AUDIT PASSED');
}
main().catch((err) => {
  console.error(err);
  process.exit(1);
});