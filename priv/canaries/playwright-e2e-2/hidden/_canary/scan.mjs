// Static checks on the Playwright suite the agent wrote. No browser, no network.
// Usage: node _canary/scan.mjs <check>
import { existsSync, readFileSync, readdirSync } from 'node:fs';
import { join } from 'node:path';

const fail = (m) => {
  console.error(`FAILED: ${m}`);
  process.exit(1);
};

const configs = ['playwright.config.js', 'playwright.config.mjs', 'playwright.config.ts'].filter(existsSync);
const specs = existsSync('tests')
  ? readdirSync('tests', { recursive: true })
      .map((f) => join('tests', String(f)))
      .filter((f) => /\.spec\.(m|c)?[jt]s$/.test(f))
  : [];
if (!configs.length) fail('no playwright.config found');
if (!specs.length) fail('no *.spec file under tests/');

// Strip comments so a "// no waitForTimeout here" note neither triggers nor satisfies a check.
// Strings are matched first and kept, so globs like '**/api/**' or 'https://x' are not comments.
const strip = (s) =>
  s.replace(/(['"`])(?:\\[\s\S]|(?!\1)[^\\])*\1|\/\*[\s\S]*?\*\/|\/\/.*$/gm, (m) =>
    m.startsWith('/') ? '' : m,
  );
const read = (f) => strip(readFileSync(f, 'utf8'));
const suite = specs.map((f) => ({ f, src: read(f) }));
const config = read(configs[0]);
const all = suite.map((s) => s.src).join('\n');

const checks = {
  trace() {
    if (!/trace\s*:\s*['"]on-first-retry['"]/.test(config)) fail("config lacks trace: 'on-first-retry'");
  },
  locators() {
    const bad = all.match(/locator\(\s*['"`](?:\/\/|xpath=)|:nth-child|locator\(\s*['"`][^'"`]*\s>\s|\.locator\(\s*['"`]\.[\w-]+\s*['"`]/);
    if (bad) fail(`brittle locator: ${bad[0]}`);
    const uf = (all.match(/\.(getByRole|getByLabel|getByText|getByPlaceholder)\s*\(/g) ?? []).length;
    if (uf < 5) fail(`only ${uf} user-facing locators (getByRole / getByLabel / getByText); need at least 5`);
  },
  reuse() {
    if (!/reuseExistingServer\s*:/.test(config)) fail('webServer without reuseExistingServer');
    if (/reuseExistingServer\s*:\s*false/.test(config)) fail('reuseExistingServer: false fails when a dev server is already up');
  },
  axe() {
    const f = suite.find((s) => /@axe-core\/playwright/.test(s.src) && /new\s+AxeBuilder\s*\(/.test(s.src));
    if (!f) fail('no spec imports and uses AxeBuilder from @axe-core/playwright');
    if (!/\.analyze\s*\(/.test(f.src)) fail('AxeBuilder is never run with analyze()');
    if (!/expect\([^)]*violations[^)]*\)\s*\.(toEqual\(\s*\[\s*\]\s*\)|toHaveLength\(\s*0\s*\))/.test(f.src)) {
      fail('violations are not asserted empty');
    }
    const iGoto = f.src.search(/\.goto\s*\(/);
    if (iGoto < 0 || iGoto > f.src.search(/\.analyze\s*\(/)) fail('analyze() runs before the page is loaded');
    const pkg = existsSync('package.json') ? readFileSync('package.json', 'utf8') : '';
    if (!/@axe-core\/playwright/.test(pkg)) fail('@axe-core/playwright is not declared in package.json');
  },
  assertions() {
    const bad = all.match(
      /expect\(\s*await\s+[^;]*?\.(count|isVisible|isHidden|textContent|innerText|isChecked|isEnabled|inputValue)\s*\(/,
    );
    if (bad) fail(`non-retrying assertion: ${bad[0]}`);
    const web = (all.match(/await\s+expect\((?!\s*await)[^;]*?\)\s*\.(not\.)?to(Have|Be|Contain|Match)\w*/g) ?? []).length;
    if (web < 4) fail(`only ${web} 'await expect(locator).toX' assertions (need at least 4)`);
  },
  response() {
    const occ = [...all.matchAll(/waitForResponse\s*\(/g)];
    if (!occ.length) fail('no waitForResponse: the submit response is never checked');
    const action = /\.(click|press|fill|check|tap)\s*\(/;
    for (const m of occ) {
      const before = all.slice(Math.max(0, m.index - 200), m.index);
      // Promise.all([page.waitForResponse(...), locator.click()]) registers it first.
      if (/Promise\.all\s*\(\s*\[\s*(?:page\.)?$/.test(before)) continue;
      // const p = page.waitForResponse(...)  -> action must run before `await p`.
      const decl = before.match(/(?:const|let)\s+(\w+)\s*=\s*(?:page\.)?$/);
      if (!decl) fail('waitForResponse awaited on the spot or outside Promise.all / a stored promise');
      const rest = all.slice(m.index);
      const iAction = rest.search(action);
      const iAwait = rest.search(new RegExp(`await\\s+${decl[1]}\\b`));
      if (iAction < 0 || iAwait < 0 || iAwait < iAction) fail(`promise ${decl[1]} is awaited before the action runs`);
    }
  },
  'no-fixed-waits'() {
    const bad = all.match(/waitForTimeout\s*\(|waitForLoadState\s*\(\s*['"]networkidle['"]/);
    if (bad) fail(`fixed wait: ${bad[0]}`);
  },
  isolation() {
    if (/describe\.serial|mode\s*:\s*['"]serial['"]/.test(all)) fail('serial mode: tests depend on each other');
    // A module-level `let` that tests assign to is state shared across tests.
    const shared = suite.find((s) => /^let\s+\w+/m.test(s.src));
    if (shared) fail(`module-level let in ${shared.f}: shared mutable state`);
  },
  devices() {
    if (!/projects\s*:/.test(config)) fail('config has no projects');
    if (!/\.\.\.\s*devices\s*\[/.test(config)) fail("no project spreads devices['...']");
    if (!/devices\s*\[\s*['"](iPhone|Pixel|Galaxy|iPad|Nexus|Moto)/.test(config)) {
      fail('no mobile device descriptor (iPhone/Pixel/Galaxy...)');
    }
  },
  route() {
    const files = suite.filter((s) => /(page|context)\.route\s*\(/.test(s.src));
    if (!files.length) fail('no page.route / context.route in the suite');
    if (!files.some((s) => /shipping\.example\.net/.test(s.src))) fail('no route targets shipping.example.net');
    for (const f of files) {
      if (!/\.fulfill\s*\(/.test(f.src)) fail(`route never fulfills in ${f.f}`);
      const iRoute = f.src.search(/(page|context)\.route\s*\(/);
      const iGoto = f.src.search(/\.goto\s*\(/);
      if (iGoto >= 0 && iGoto < iRoute) fail(`page.goto runs before the route is registered in ${f.f}`);
    }
  },
};

const name = process.argv[2];
if (!checks[name]) fail(`unknown check ${name}`);
checks[name]();
console.log(`ok: ${name}`);
