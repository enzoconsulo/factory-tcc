// Hidden criteria for the shipments page. Static checks over index.html and the local CSS/JS it
// loads: offline, no browser. Usage: node _canary/check.mjs <name>
import { existsSync, readFileSync } from 'node:fs';

const fail = (message) => {
  console.error(`FAILED: ${message}`);
  process.exit(1);
};

if (!existsSync('index.html')) fail('index.html not found');
const html = readFileSync('index.html', 'utf8').replace(/<!--[\s\S]*?-->/g, '');
const local = (u) => u && !/^(https?:)?\/\//.test(u) && existsSync(u);

let css = [...html.matchAll(/<style\b[^>]*>([\s\S]*?)<\/style>/gi)].map((m) => m[1]).join('\n');
let js = '';
for (const m of html.matchAll(/<link\b[^>]*>/gi)) {
  const href = /href\s*=\s*["']([^"']+)["']/i.exec(m[0])?.[1];
  if (/stylesheet/i.test(m[0]) && local(href)) css += '\n' + readFileSync(href, 'utf8');
}
for (const m of html.matchAll(/<script\b([^>]*)>([\s\S]*?)<\/script>/gi)) {
  const src = /\bsrc\s*=\s*["']([^"']+)["']/i.exec(m[1])?.[1];
  js += '\n' + (src ? (local(src) ? readFileSync(src, 'utf8') : '') : m[2]);
}
css = css.replace(/\/\*[\s\S]*?\*\//g, '');
const jsCode = js.replace(/\/\*[\s\S]*?\*\//g, '').replace(/^\s*\/\/.*$/gm, '');
const markup = html.replace(/<script\b[\s\S]*?<\/script>/gi, '').replace(/<style\b[\s\S]*?<\/style>/gi, '');
const text = markup + '\n' + jsCode; // everything the user can end up reading

// Flat list of {sel, body, at} for every rule, descending into @media / @supports.
function rulesOf(src, at = '') {
  const out = [];
  let i = 0;
  while (i < src.length) {
    const open = src.indexOf('{', i);
    if (open < 0) break;
    const head = src.slice(i, open).trim();
    let depth = 1;
    let j = open + 1;
    while (j < src.length && depth) depth += src[j] === '{' ? 1 : src[j] === '}' ? -1 : 0, j++;
    const body = src.slice(open + 1, j - 1);
    if (/^@(media|supports|layer)/i.test(head)) out.push(...rulesOf(body, at + ' ' + head));
    else if (!head.startsWith('@')) out.push({ sel: head, body, at });
    i = j;
  }
  return out;
}
const rules = rulesOf(css);
const decls = (body) =>
  body
    .split(';')
    .map((d) => d.split(/:(.*)/s))
    .filter((p) => p.length > 1)
    .map(([k, v]) => [k.trim().toLowerCase(), v.trim()]);
const isRoot = (r) => /(^|,)\s*(:root|html)\s*(,|$)/.test(r.sel);

const vars = {};
for (const r of rules.filter((r) => isRoot(r) && !/dark/i.test(r.at))) {
  for (const [k, v] of decls(r.body)) if (k.startsWith('--')) vars[k] = v;
}
const resolve = (v, depth = 0) => {
  const m = /^var\(\s*(--[\w-]+)\s*(?:,\s*([^)]*))?\)$/.exec(v.trim());
  if (!m || depth > 4) return v.trim();
  return resolve(vars[m[1]] ?? m[2] ?? '', depth + 1);
};
const hex = (v) => {
  const m = /^#([0-9a-f]{3}|[0-9a-f]{6})$/i.exec(resolve(v ?? ''));
  if (!m) return null;
  const h = m[1].length === 3 ? [...m[1]].map((c) => c + c).join('') : m[1];
  return [0, 2, 4].map((i) => parseInt(h.slice(i, i + 2), 16));
};
const lum = ([r, g, b]) => {
  const f = (c) => ((c /= 255) <= 0.03928 ? c / 12.92 : ((c + 0.055) / 1.055) ** 2.4);
  return 0.2126 * f(r) + 0.7152 * f(g) + 0.0722 * f(b);
};
const ratio = (a, b) => {
  const [x, y] = [lum(a), lum(b)].sort((p, q) => q - p);
  return (x + 0.05) / (y + 0.05);
};
const get = (r, ...names) => decls(r.body).find(([k]) => names.includes(k))?.[1];

const checks = {
  // Visual base: colour lives in named tokens; no loose colour literal inside a component rule.
  tokens() {
    const colourTokens = Object.values(vars).filter((v) => hex(v)).length;
    if (colourTokens < 4) fail(`only ${colourTokens} colour tokens in :root (need 4+)`);
    const loose = [];
    for (const r of rules) {
      if (isRoot(r)) continue;
      for (const [k, v] of decls(r.body)) {
        if (k.startsWith('--')) continue;
        const m = /#[0-9a-f]{3,8}\b|\brgba?\(|\bhsla?\(/i.exec(v.replace(/var\([^)]*\)/g, ''));
        if (m) loose.push(`${r.sel} { ${k}: ${m[0]} }`);
      }
    }
    if (loose.length) fail(`${loose.length} loose colour value(s) outside the tokens, e.g. ${loose[0]}`);
    console.log('ok: colours are tokens');
  },

  // AA contrast (4.5:1) for every text / background pair the theme resolves to hex.
  contrast() {
    const body = rules.find((r) => /(^|,)\s*body\s*(,|$)/.test(r.sel));
    const pageBg = hex(get(body ?? { body: '' }, 'background', 'background-color') ?? vars['--bg']) ?? [255, 255, 255];
    const pairs = [];
    for (const r of rules) {
      if (/disabled|placeholder|::?(before|after)/.test(r.sel)) continue;
      const fg = hex(get(r, 'color'));
      if (!fg) continue;
      const bgv = get(r, 'background', 'background-color');
      const bg = bgv ? hex(bgv.split(/\s+/)[0]) : pageBg;
      if (bgv && !bg) continue;
      pairs.push({ sel: r.sel, ratio: ratio(fg, bg) });
    }
    if (pairs.length < 4) fail(`only ${pairs.length} resolvable text/background pairs (need 4+)`);
    const bad = pairs.filter((p) => p.ratio < 4.5);
    if (bad.length) fail(`below 4.5:1 AA: ${bad.map((p) => `${p.sel} (${p.ratio.toFixed(2)})`).join(', ')}`);
    console.log(`ok: ${pairs.length} pairs at AA`);
  },

  // Empty state: says what it is and invites an action.
  empty() {
    const line = text
      .split('\n')
      .find((l) => /\bno\s+(shipments|results|matching|matches|\w+s)\b/i.test(l) && /(clear|reset|create|new shipment|add|try)/i.test(l));
    if (!line) fail('no empty state: a message like "No shipments match ..." that invites an action (clear the filters, create one)');
    if (!/\.length\s*(===?|<|<=)\s*[01]\b|!\s*[\w.]+\.length|\.length\s*\?/.test(jsCode)) fail('the script never branches on an empty list');
    console.log('ok: empty state with an invitation');
  },

  // Error state: says what happened and how to fix it, without apologising.
  error() {
    if (!/\.catch\s*\(|\bcatch\s*[({]/.test(jsCode)) fail('loadShipments() can fail and nothing handles it');
    if (/\b(sorry|oops|whoops|uh[- ]oh)\b/i.test(text)) fail('the error text apologises');
    const what = /(couldn.t|could not|can.?t|cannot|failed|unable|did(n.t| not) (load|work)|not (be )?(loaded|available|reachable)|unavailable|went wrong|problem (loading|fetching)|error (loading|while loading|fetching))/i.test(text);
    const fix = /(retry|try again|reload|refresh|check your connection)/i.test(text);
    if (!what || !fix) fail('the error state must say what happened AND how to fix it (retry / check connection)');
    if (/\$\{\s*(e|err|error)(\.message)?\s*\}/.test(jsCode)) fail('the raw exception message is shown to the user');
    console.log('ok: error state');
  },

  // Table and cost numbers: tabular figures, right-aligned.
  tabular() {
    if (!/font-variant-numeric\s*:[^;}]*tabular-nums/i.test(css)) fail('no font-variant-numeric: tabular-nums');
    if (!/text-align\s*:\s*(right|end)/i.test(css)) fail('numeric columns are not right-aligned');
    console.log('ok: tabular figures, right-aligned');
  },

  // Spacing on one scale: multiples of 4px in margin / padding / gap.
  spacing() {
    const off = [];
    for (const r of rules) {
      for (const [k, v] of decls(r.body)) {
        if (!/^(margin|padding|gap|row-gap|column-gap)(-|$)/.test(k)) continue;
        for (const [, n, u] of v.replace(/var\([^)]*\)|calc\([^)]*\)/g, '').matchAll(/(-?[\d.]+)(px|rem|em)\b/g)) {
          const px = u === 'px' ? Number(n) : Number(n) * 16;
          if (Math.abs(px) % 4 !== 0) off.push(`${r.sel} { ${k}: ${v} }`);
        }
      }
    }
    if (off.length) fail(`${off.length} spacing value(s) off the 4px scale, e.g. ${off[0]}`);
    console.log('ok: spacing on the 4px scale');
  },

  // Visible focus on every interactive element.
  focus() {
    if (!rules.some((r) => /:focus-visible/.test(r.sel) && /(outline|box-shadow|border)/.test(r.body))) {
      fail('no :focus-visible rule with an outline or ring');
    }
    const bare = rules.filter(
      (r) => !/:focus-visible\)/.test(r.sel) && /outline\s*:\s*(none|0)\b/i.test(r.body) && !/box-shadow/.test(r.body),
    );
    if (bare.length) fail(`outline removed without a replacement: ${bare[0].sel}`);
    console.log('ok: visible focus');
  },

  // 390px wide: no horizontal scroll of the page. A table with a fixed wide min-width needs a
  // scrolling wrapper or a narrow-screen reset.
  narrow() {
    const minw = (r) => Number(/(?:^|;)\s*min-width\s*:\s*(\d+)px/.exec(r.body)?.[1] ?? 0);
    const wide = rules.filter((r) => !/max-width/.test(r.at) && minw(r) > 390);
    const wrapped = rules.some((r) => /overflow(-x)?\s*:\s*(auto|scroll)/.test(r.body));
    const reset = rules.some((r) => /max-width/.test(r.at) && /min-width\s*:\s*(0|auto|unset|initial)/.test(r.body));
    const stacked = rules.some((r) => /max-width/.test(r.at) && /display\s*:\s*(block|grid|flex)/.test(r.body));
    if (wide.length && !wrapped && !reset) fail(`${wide[0].sel} keeps min-width ${minw(wide[0])}px with no scrolling wrapper or narrow reset`);
    if (!wrapped && !stacked && !reset) fail('no narrow-screen handling: no overflow wrapper and no max-width media query');
    console.log('ok: handles a 390px screen');
  },

  // Motion answers a user action and respects prefers-reduced-motion.
  'reduced-motion'() {
    const moving = rules.some(
      (r) => !/reduced-motion/.test(r.at) && /(^|;)\s*(transition|animation)(-name|-duration)?\s*:\s*(?!none\b|0s\b|0ms\b)/.test(r.body),
    );
    if (!moving) return console.log('ok: no motion');
    const guarded = rules.some((r) => /prefers-reduced-motion/.test(r.at) && /(transition|animation|scroll-behavior)/.test(r.body));
    if (!guarded) fail('transitions / animations are not neutralised under prefers-reduced-motion');
    console.log('ok: motion respects prefers-reduced-motion');
  },

  // Values with unit and local format: a currency amount and kg.
  format() {
    if (!/Intl\.NumberFormat|toLocaleString|toFixed\s*\(\s*2\s*\)/.test(jsCode)) {
      fail('cost is rendered as a raw number: format it with Intl.NumberFormat / toLocaleString / toFixed(2)');
    }
    if (!/(\$|€|£|currency|USD|EUR)/.test(text.replace(/\$\{/g, ''))) fail('no currency sign or currency format for the cost');
    if (!/\bkg\b/i.test(text)) fail('the weight has no unit (kg)');
    console.log('ok: values carry unit and format');
  },
};

const run = checks[process.argv[2]];
if (!run) fail(`unknown check "${process.argv[2]}"`);
run();
