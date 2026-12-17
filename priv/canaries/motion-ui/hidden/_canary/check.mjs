// Hidden criteria for the tool library menu and panel. Static checks over the CSS index.html loads
// (inline <style> and local stylesheets) and the local scripts: offline, no browser.
// Every check first asks that the menu AND the panel move (a CSS transition or animation on each).
// Usage: node _canary/check.mjs <name>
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

// --- CSS parsing: flat rules {sel, body, at} (nesting and & resolved), keyframes bodies -----------
function split(src) {
  const blocks = [];
  let flat = '';
  let i = 0;
  while (i < src.length) {
    const open = src.indexOf('{', i);
    if (open < 0) {
      flat += src.slice(i);
      break;
    }
    const before = src.slice(i, open);
    const cut = Math.max(before.lastIndexOf(';'), before.lastIndexOf('}'));
    flat += before.slice(0, cut + 1);
    let depth = 1;
    let j = open + 1;
    while (j < src.length && depth) depth += src[j] === '{' ? 1 : src[j] === '}' ? -1 : 0, j++;
    blocks.push({ head: before.slice(cut + 1).trim(), body: src.slice(open + 1, j - 1) });
    i = j;
  }
  return { flat, blocks };
}
const rules = [];
const keyframes = [];
function walk(src, at, parent) {
  const { flat, blocks } = split(src);
  if (parent !== null && flat.trim()) rules.push({ sel: parent, body: flat, at });
  for (const { head, body } of blocks) {
    if (/^@(-webkit-)?keyframes/i.test(head)) keyframes.push(body);
    else if (/^@(media|supports|layer|container|starting-style)/i.test(head)) walk(body, `${at} ${head}`.trim(), parent);
    else if (head.startsWith('@')) continue;
    else {
      const sel =
        parent === null
          ? head
          : head
              .split(',')
              .map((h) => (h.includes('&') ? h.replace(/&/g, parent) : `${parent} ${h.trim()}`))
              .join(', ');
      walk(body, at, sel);
    }
  }
}
walk(css, '', null);

const decls = (body) =>
  body
    .split(';')
    .map((d) => d.split(/:(.*)/s))
    .filter((p) => p.length > 1)
    .map(([k, v]) => [k.trim().toLowerCase(), v.replace(/!important/i, '').trim()]);

const vars = {};
for (const r of rules) for (const [k, v] of decls(r.body)) if (k.startsWith('--') && !(k in vars)) vars[k] = v;
const resolve = (v, depth = 0) =>
  depth > 5
    ? v
    : v.replace(/var\(\s*(--[\w-]+)\s*(?:,\s*([^()]*(?:\([^()]*\))?[^()]*))?\)/g, (_, name, fb) =>
        resolve(vars[name] ?? fb ?? '', depth + 1),
      );

// Split at top-level separators (commas or spaces), keeping parentheses together.
function splitTop(value, sep) {
  const out = [];
  let depth = 0;
  let cur = '';
  for (const ch of value) {
    if (ch === '(') depth++;
    if (ch === ')') depth--;
    if (depth === 0 && (sep === ',' ? ch === ',' : /\s/.test(ch))) {
      if (cur.trim()) out.push(cur.trim());
      cur = '';
    } else cur += ch;
  }
  if (cur.trim()) out.push(cur.trim());
  return out;
}
const ms = (t) => {
  const m = /^(-?[\d.]+)(ms|s)$/i.exec(t);
  return m ? parseFloat(m[1]) * (m[2].toLowerCase() === 's' ? 1000 : 1) : null;
};
const EASE = /^(ease|ease-in|ease-out|ease-in-out|linear|step-start|step-end|steps\(.*\)|cubic-bezier\(.*\)|linear\(.*\))$/i;
const DISCRETE = /^(visibility|display|overlay|pointer-events|content-visibility|z-index)$/;
const ANIM_WORDS = /^(infinite|alternate|alternate-reverse|reverse|normal|forwards|backwards|both|running|paused|none|[\d.]+)$/i;

// What one rule moves: transitioned properties, durations, curves, animation names.
function motion(rule) {
  const m = { props: [], durs: [], eases: [], anims: [], none: false };
  for (const [k, raw] of decls(rule.body)) {
    const v = resolve(raw);
    if (k === 'transition') {
      for (const item of splitTop(v, ',')) {
        if (/^none$/i.test(item)) {
          m.none = true;
          continue;
        }
        const t = splitTop(item, ' ');
        const times = t.map(ms).filter((x) => x !== null);
        const prop = (t.find((x) => ms(x) === null && !EASE.test(x) && !/^(allow-discrete|normal)$/i.test(x)) ?? 'all').toLowerCase();
        m.props.push(prop);
        // A discrete property (visibility, display...) flips, it does not move: its timing is not motion.
        if (DISCRETE.test(prop)) continue;
        m.durs.push(times[0] ?? 0);
        if ((times[0] ?? 0) > 0) m.eases.push(...t.filter((x) => EASE.test(x)));
      }
    } else if (k === 'transition-property') m.props.push(...splitTop(v, ',').map((x) => x.toLowerCase()));
    else if (k === 'transition-duration' || k === 'animation-duration') m.durs.push(...splitTop(v, ',').map((x) => ms(x) ?? 0));
    else if (k === 'transition-timing-function' || k === 'animation-timing-function') m.eases.push(...splitTop(v, ','));
    else if (k === 'animation-name') m.anims.push(...splitTop(v, ',').filter((x) => !/^none$/i.test(x)));
    else if (k === 'animation') {
      for (const item of splitTop(v, ',')) {
        if (/^none$/i.test(item)) {
          m.none = true;
          continue;
        }
        const t = splitTop(item, ' ');
        const times = t.map(ms).filter((x) => x !== null);
        m.durs.push(times[0] ?? 0);
        m.eases.push(...t.filter((x) => EASE.test(x)));
        const name = t.find((x) => ms(x) === null && !EASE.test(x) && !ANIM_WORDS.test(x));
        if (name) m.anims.push(name);
      }
    }
  }
  return m;
}

const REDUCE = /prefers-reduced-motion\s*:\s*reduce/i;
const subjects = (sel) =>
  sel.split(',').map((s) => s.trim().split(/\s*[\s>+~]\s*(?![^[]*\])/).filter(Boolean).pop() ?? '');
const kindOf = (sel) => {
  const kinds = new Set();
  for (const s of subjects(sel)) {
    if (/(^|[.#_"'=-])menu($|[^\w-])/i.test(s)) kinds.add('menu');
    if (/(^|[.#_"'=-])panel($|[^\w-])/i.test(s)) kinds.add('panel');
  }
  return kinds;
};
const CLOSED = /(clos(ed|ing)|\[hidden\]|aria-hidden\s*=\s*["']?true|:not\([^)]*(open|show|visible|active|expanded)[^)]*\))/i;
const OPEN = /(\bopen\b|\bshow\b|\bshown\b|\bvisible\b|\bactive\b|expanded\s*=\s*["']?true|:popover-open|:not\(\s*\[(hidden|inert)\]\s*\)|aria-hidden\s*=\s*["']?false|:modal)/i;

const moving = rules.filter((r) => !REDUCE.test(r.at) && !/starting-style/i.test(r.at));
const component = (kind) => moving.filter((r) => kindOf(r.sel).has(kind) && !/:hover/i.test(r.sel));
const moves = (kind) =>
  component(kind).some((r) => {
    const m = motion(r);
    return m.durs.some((d) => d > 0);
  });
const needMotion = () => {
  if (!moves('menu')) fail('the account menu does not move: no CSS transition or animation on it');
  if (!moves('panel')) fail('the filters panel does not move: no CSS transition or animation on it');
};

const checks = {
  // Both fade: a hidden element cannot fade, so the closed state is opacity 0, not only a transform.
  fade() {
    needMotion();
    for (const kind of ['menu', 'panel']) {
      if (!component(kind).some((r) => motion(r).props.includes('opacity'))) {
        fail(`the ${kind} does not fade: its transition has no opacity`);
      }
    }
    console.log('ok: the menu and the panel fade');
  },

  // The exit leaves with ease-in (nobody waits on it): the closed state's transition reads an ease-in curve.
  'exit-curve'() {
    needMotion();
    const easeIn = (e) => {
      if (/^ease-in$/i.test(e)) return true;
      const m = /^cubic-bezier\(\s*([-\d.]+)\s*,\s*([-\d.]+)\s*,\s*([-\d.]+)\s*,\s*([-\d.]+)\s*\)$/i.exec(e);
      return Boolean(m) && +m[2] < +m[1] && +m[3] >= 0.6;
    };
    const exits = ['menu', 'panel'].some((kind) =>
      component(kind)
        .filter((r) => CLOSED.test(r.sel) || !OPEN.test(r.sel))
        .some((r) => motion(r).eases.some(easeIn)),
    );
    if (!exits) fail('neither the menu nor the panel leaves with an ease-in curve');
    console.log('ok: the exit leaves with ease-in');
  },

  // Escape is a keyboard action: it closes at once, without the animation.
  keyboard() {
    needMotion();
    const at = jsCode.search(/['"`]Esc(ape)?['"`]/);
    if (at < 0) fail('Escape no longer closes the menu and the panel');
    const rest = jsCode.slice(at);
    const end = rest.search(/\n\s*\}\s*\)\s*;?/);
    const branch = (end < 0 ? rest : rest.slice(0, end)).replace(/\/\/.*$/gm, '');
    if (!/(instant|immediate|no-?anim|no-?motion|skip-?(anim|motion|transition)|animate\s*[:=]\s*false|transition)/i.test(branch)) {
      fail('Escape closes the menu and the panel with the same animation as a click');
    }
    console.log('ok: Escape closes without the animation');
  },

  // Exit faster than entry: the open state carries the longer transition (or the closing one the shorter).
  'exit-faster'() {
    needMotion();
    const asymmetric = ['menu', 'panel'].some((kind) => {
      const rs = component(kind).map((r) => ({
        closed: CLOSED.test(r.sel),
        open: !CLOSED.test(r.sel) && OPEN.test(r.sel),
        durs: decls(r.body).some(([k]) => k.startsWith('transition')) ? motion(r).durs.filter((d) => d > 0) : [],
      }));
      const max = (xs) => (xs.length ? Math.max(...xs) : -Infinity);
      const min = (xs) => (xs.length ? Math.min(...xs) : Infinity);
      const open = rs.filter((r) => r.open).flatMap((r) => r.durs);
      const notOpen = rs.filter((r) => !r.open).flatMap((r) => r.durs);
      const closed = rs.filter((r) => r.closed).flatMap((r) => r.durs);
      const notClosed = rs.filter((r) => !r.closed).flatMap((r) => r.durs);
      return max(open) > min(notOpen) || min(closed) < max(notClosed);
    });
    if (!asymmetric) fail('the menu and the panel close as slowly as they open: give the exit the shorter transition');
    console.log('ok: the exit is faster than the entry');
  },

  // One custom curve, declared once as a custom property and read through var(); never linear.
  curve() {
    needMotion();
    if (!Object.values(vars).some((v) => /cubic-bezier\(/i.test(v))) fail('no custom curve declared as a custom property');
    for (const r of rules) {
      const literal = decls(r.body).find(([k, v]) => !k.startsWith('--') && /cubic-bezier\(/i.test(v));
      if (literal) fail(`\`${r.sel}\` writes a cubic-bezier inline instead of reading the curve's custom property`);
      if (motion(r).eases.some((e) => /^linear$/i.test(e))) fail(`\`${r.sel}\` uses linear on interface motion`);
    }
    if (/cubic-bezier\(/i.test(jsCode)) fail('a script writes a cubic-bezier inline');
    for (const kind of ['menu', 'panel']) {
      const reads = component(kind).some((r) =>
        decls(r.body).some(
          ([k, v]) => /^(transition|transition-timing-function)$/.test(k) && /var\(\s*--/.test(v) && /cubic-bezier\(/i.test(resolve(v)),
        ),
      );
      if (!reads) fail(`the ${kind}'s transition does not read the custom curve through var()`);
    }
    console.log('ok: one custom curve, read through var()');
  },

  // Reduced motion drops the movement and keeps the fade (it does not zero every duration).
  'reduced-motion'() {
    needMotion();
    const reduced = rules.filter((r) => REDUCE.test(r.at));
    if (reduced.length) {
      const zeroes = reduced.some((r) => {
        const m = motion(r);
        return m.none || m.durs.some((d) => d < 50);
      });
      const fade = reduced.some((r) => {
        const m = motion(r);
        return m.props.includes('opacity') && m.durs.some((d) => d >= 50);
      });
      const drops = reduced.some((r) => {
        const d = decls(r.body);
        const m = motion(r);
        return (
          d.some(([k, v]) => /^(transform|translate|scale|rotate)$/.test(k) && /^none$/i.test(resolve(v))) ||
          (m.props.length > 0 && m.props.includes('opacity') && !m.props.some((p) => /^(transform|translate|scale|all)$/.test(p)))
        );
      });
      if (!drops) fail('under prefers-reduced-motion the menu and the panel still slide or scale');
      if (zeroes && !fade) fail('prefers-reduced-motion zeroes every transition: keep the opacity fade');
      return console.log('ok: reduced motion keeps the fade and drops the movement');
    }
    const gated = rules.filter((r) => /prefers-reduced-motion\s*:\s*no-preference/i.test(r.at));
    const moveGated = gated.some(
      (r) => decls(r.body).some(([k]) => /^(transform|translate|scale)$/.test(k)) || motion(r).props.includes('transform'),
    );
    const fadeOutside = moving.some((r) => !/no-preference/i.test(r.at) && motion(r).props.includes('opacity'));
    if (!(moveGated && fadeOutside)) fail('no prefers-reduced-motion handling that keeps the fade and drops the movement');
    console.log('ok: movement only under no-preference, the fade for everyone');
  },

  // Every :hover rule sits under @media (hover: hover): touch screens fire a hover on tap.
  hover() {
    needMotion();
    const hovers = rules.filter((r) => /:hover/i.test(r.sel));
    if (!hovers.length) fail('the hover effects of the page were removed');
    const loose = hovers.find((r) => !/\(\s*(any-)?hover\s*:\s*hover\s*\)/i.test(r.at));
    if (loose) fail(`\`${loose.sel}\` is not under @media (hover: hover)`);
    console.log('ok: every hover is gated by (hover: hover)');
  },

};

const name = process.argv[2];
if (!checks[name]) fail(`unknown check ${name}; one of: ${Object.keys(checks).join(', ')}`);
checks[name]();
