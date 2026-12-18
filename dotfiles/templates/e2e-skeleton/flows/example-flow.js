// Example e2e flow module — fleet template (dotfiles/templates/e2e-skeleton).
//
// Contract: export { name, run }. run receives
//   { page, ctx, base, check, cfg }
//   page   — a Playwright page on the isolated server (base)
//   ctx    — its browser context (ctx.request for direct API probes)
//   base   — the server origin
//   check  — (name, ok, extra?) — ok prints immediately, FAIL accumulates
//   cfg    — the parsed e2e config
// Throwing out of run() is caught by the harness and recorded as a flow
// failure; the next flow still runs.
//
// This module demonstrates the PATTERNS only — replace every selector,
// route, and assertion with the app's real flows (they stay per-app).
module.exports = {
  name: 'example-flow',
  async run({ page, base, check }) {
    // --- pattern 1: a page renders its seeded content -------------------
    await page.goto(base + '/', { waitUntil: 'networkidle' });
    check('home renders', (await page.textContent('h1')).length > 0);
    // seeded fixture referenced by its STABLE slug (created by the seed
    // script — never scrape list pages to discover entity ids)
    await page.goto(base + '/items/item-alpha', { waitUntil: 'networkidle' });
    check('detail view of a seeded fixture', (await page.content()).includes('item-alpha'));

    // --- pattern 2: drive a real form through the UI ---------------------
    await page.goto(base + '/items', { waitUntil: 'networkidle' });
    await page.fill('input[name="title"]', 'e2e fixture row');
    await page.click('button[type="submit"]');
    await page.waitForLoadState('networkidle');
    check('form add lands', (await page.content()).includes('e2e fixture row'));
    // the server is the boundary, not the UI: a duplicate create is
    // refused server-side even if the form would allow it
    const dup = await ctx_probe_create(ctxRequest(page), base, 'item-alpha');
    check('duplicate create refused by the server', dup.refused, JSON.stringify(dup).slice(0, 120));

    // --- pattern 3: deterministic edge cases via edge-level stubbing ------
    // Stub ONLY at the network edge (here: window.fetch), restore right
    // after, and assert the UI's reaction — never restructure the page.
    await page.evaluate(() => {
      window.__realFetch = window.fetch;
      window.fetch = async () => ({
        json: async () => ({ feedback: 'stubbed edge response', ok: false }),
      });
    });
    await page.click('button[data-action="stubbed"]');
    await page.waitForSelector('[data-feedback]:not([hidden])', { timeout: 4000 });
    check('edge-stubbed feedback surfaces', (await page.locator('[data-feedback]').innerText()).includes('stubbed'));
    await page.evaluate(() => {
      window.fetch = window.__realFetch;
    });

    // --- pattern 4: a destructive confirm is in-page, never native -------
    await page.evaluate(() => {
      window.__confirmCalls = 0;
      window.confirm = function () {
        window.__confirmCalls += 1;
        return true;
      };
    });
    await page.click('[data-action="destructive"]');
    await page.waitForSelector('dialog[open]', { timeout: 4000 });
    check('confirm dialog opens in-page', true);
    await page.keyboard.press('Escape');
    check('escape cancels', (await page.locator('dialog[open]').count()) === 0);
    check('native confirm never fires', (await page.evaluate(() => window.__confirmCalls)) === 0);
  },
};

// --- tiny helpers (pattern-local; move/adapt per app) ----------------------
function ctxRequest(page) {
  return page.context().request;
}
async function ctx_probe_create(request, base, slug) {
  const res = await request.post(base + '/api/items', {
    data: { slug },
  });
  return { refused: res.status() >= 400, status: res.status() };
}