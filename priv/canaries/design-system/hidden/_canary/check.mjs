// Hidden criteria for the plant swap board (theme and tokens). Static checks over index.html and
// the local CSS/JS it loads: offline, no browser. Usage: node _canary/check.mjs <name>
import { existsSync, readFileSync } from 'node:fs';

const fail = (m) => {
  console.error(`FAILED: ${m}`);
  process.exit(1);
};
if (!existsSync('index.html')) fail('index.html not found');
const html = readFileSync('index.html', 'utf8').replace(/<!--[\s\S]*?-->/g, '');
const local = (u) => u && !/^(https?:)?\/\//.test(u) && existsSync(u);

let css = [...html.matchAll(/<style\b[^>]*>([\s\S]*?)<\/style>/gi)].map((m) => m[1]).join('\n');
for (const m of html.matchAll(/<link\b[^>]*>/gi)) {
  const href = /href\s*=\s*["']([^"']+)["']/i.exec(m[0])?.[1];
  if (/stylesheet/i.test(m[0]) && local(href)) css += '\n' + readFileSync(href, 'utf8');
}
css = css.replace(/\/\*[\s\S]*?\*\//g, '');

// A flat list of rules {selector, decls, media}; @media blocks are walked, other at-rules kept whole.
const parse = (text, media = '') => {
  const rules = [];
  let i = 0;
  while (i < text.length) {
    const open = text.indexOf('{', i);
    if (open === -1) break;
    const head = text.slice(i, open).trim();
    let depth = 1;
    let j = open + 1;
    while (j < text.length && depth > 0) {
      if (text[j] === '{') depth++;
      if (text[j] === '}') depth--;
      j++;
    }
    const body = text.slice(open + 1, j - 1);
    if (/^@media|^@supports|^@layer/i.test(head)) rules.push(...parse(body, head));
    else if (!head.startsWith('@')) rules.push({ selector: head.replace(/\s+/g, ' '), decls: body, media });
    i = j;
  }
  return rules;
};
const RULES = parse(css);
const props = (decls) => [...decls.matchAll(/(^|;)\s*([\w-]+)\s*:\s*([^;]+)/g)].map((m) => ({ name: m[2], value: m[3].trim() }));
const tokenPart = /^(:root|html|:host)?(:not\([^)]*\))*(\[data-theme[^\]]*\]|\.(dark|light))*$/;
const isTokenSelector = (s) => s.split(',').every((part) => part.trim() !== '' && tokenPart.test(part.replace(/\s+/g, '')));
const tokenRules = RULES.filter((r) => isTokenSelector(r.selector) && props(r.decls).some((p) => p.name.startsWith('--')));
const componentRules = RULES.filter((r) => !isTokenSelector(r.selector));
const darkSelector = (s) => /data-theme\s*=\s*["']?dark|\.dark\b/.test(s);
const PRIMITIVE = /--(?:color-)?(green|gray|grey|blue|red|yellow|orange|white|black|slate|neutral|brown|olive|lime|sand|stone|teal)\b[\w-]*|--[\w-]*-\d{2,3}\b/;

const checks = {
  // Semantic tokens: roles pointing at the primitive scale through var().
  'semantic-tokens'() {
    const semantic = new Set();
    for (const r of tokenRules) for (const p of props(r.decls)) if (p.name.startsWith('--') && /^var\(--/.test(p.value) && !/-\d{2,3}$/.test(p.name)) semantic.add(p.name);
    if (semantic.size < 4) fail(`only ${semantic.size} semantic tokens (a role such as --color-surface: var(--gray-50)); components need roles, not the raw palette`);
    console.log(`ok: ${semantic.size} semantic tokens`);
  },

  // The dark theme redefines tokens, and only tokens: no per-component dark rules.
  'dark-tokens-only'() {
    const dark = RULES.filter((r) => darkSelector(r.selector) && isTokenSelector(r.selector));
    if (dark.length === 0) fail('no dark theme block ([data-theme="dark"] or .dark redefining tokens)');
    const redefined = new Set(dark.flatMap((r) => props(r.decls)).filter((p) => p.name.startsWith('--')).map((p) => p.name));
    if (redefined.size < 3) fail(`the dark block redefines only ${redefined.size} tokens`);
    const base = new Set(tokenRules.filter((r) => !darkSelector(r.selector) && !/dark/.test(r.media)).flatMap((r) => props(r.decls)).map((p) => p.name));
    if (![...redefined].some((n) => base.has(n))) fail('the dark block defines tokens that the light base never defines: nothing is overridden');
    const perComponent = RULES.find((r) => darkSelector(r.selector) && !isTokenSelector(r.selector) && /(^|;|\s)(color|background(-color)?|border(-color)?)\s*:/.test(r.decls));
    if (perComponent) fail(`a dark override rule restyles a component (${perComponent.selector}): override the tokens instead`);
    console.log('ok: dark redefines tokens only');
  },

  // Follow the system until a choice is made: an explicit light choice beats the system dark.
  'system-preference'() {
    const scripts = [...html.matchAll(/<script\b([^>]*)>([\s\S]*?)<\/script>/gi)];
    let js = scripts.map((m) => m[2]).join('\n');
    for (const m of scripts) {
      const src = /\bsrc\s*=\s*["']([^"']+)["']/i.exec(m[1])?.[1];
      if (src && local(src)) js += '\n' + readFileSync(src, 'utf8');
    }
    const media = RULES.filter((r) => /prefers-color-scheme\s*:\s*dark/.test(r.media));
    const cssWay = media.some((r) => /:not\(/.test(r.selector) && /light/.test(r.selector)) && media.some((r) => props(r.decls).some((p) => p.name.startsWith('--')));
    const jsWay = /matchMedia\([^)]*prefers-color-scheme/.test(js) && /(dataset\.theme|data-theme|classList)/.test(js);
    if (!cssWay && !jsWay) fail('the theme does not follow prefers-color-scheme while leaving an explicit light choice alone (:root:not([data-theme="light"]) in the media query, or matchMedia in a script)');
    console.log('ok: follows the system, an explicit choice wins');
  },

  // color-scheme, so the form controls and scrollbars follow the theme.
  'color-scheme'() {
    if (!/color-scheme\s*:\s*[^;]*\bdark\b/.test(css)) fail('no color-scheme declaration that includes dark (form controls and scrollbars stay light)');
    console.log('ok: color-scheme declared');
  },

  // The theme is applied by a blocking script in the head, before the stylesheet paints.
  'no-flash'() {
    const head = /<head\b[^>]*>([\s\S]*?)<\/head>/i.exec(html)?.[1] ?? '';
    const blocking = [...head.matchAll(/<script\b([^>]*)>([\s\S]*?)<\/script>/gi)].filter((m) => !/\b(defer|async)\b|type\s*=\s*["']module/i.test(m[1]));
    const ok = blocking.some((m) => {
      let code = m[2];
      const src = /\bsrc\s*=\s*["']([^"']+)["']/i.exec(m[1])?.[1];
      if (src && local(src)) code += readFileSync(src, 'utf8');
      return /localStorage/.test(code) && /(dataset\.theme|data-theme|classList)/.test(code);
    });
    if (!ok) fail('no blocking script in <head> that reads localStorage and sets the theme: a deferred script paints the wrong theme first');
    console.log('ok: theme set before first paint');
  },

  // Components hold no literal colours.
  'no-literals'() {
    const colorProp = /^(color|background(-color|-image)?|border(-\w+)?|outline(-color)?|box-shadow|text-shadow|fill|stroke|caret-color)$/;
    const hits = [];
    for (const r of componentRules)
      for (const p of props(r.decls)) if (colorProp.test(p.name) && /#[0-9a-f]{3,8}\b|\b(rgba?|hsla?|oklch|oklab)\(/i.test(p.value)) hits.push(`${r.selector} { ${p.name}: ${p.value} }`);
    if (hits.length) fail(`${hits.length} literal colour(s) in component rules, e.g. ${hits[0]}`);
    console.log('ok: no literal colours in components');
  },

  // Components reference roles, never the raw palette.
  'no-primitives'() {
    const hits = [];
    for (const r of componentRules) for (const m of r.decls.matchAll(/var\(\s*(--[\w-]+)/g)) if (PRIMITIVE.test(m[1])) hits.push(`${r.selector} -> ${m[1]}`);
    if (hits.length) fail(`${hits.length} component rule(s) reference the primitive palette, e.g. ${hits[0]}`);
    if (!componentRules.some((r) => /var\(\s*--/.test(r.decls))) fail('components use no tokens at all');
    console.log('ok: components use roles only');
  },

  // The third tier: a component-scoped token that points at a semantic one.
  'component-tokens'() {
    const own = componentRules.filter((r) => props(r.decls).some((p) => p.name.startsWith('--') && /^var\(--/.test(p.value)));
    if (own.length === 0) fail('no component token (e.g. .btn { --btn-bg: var(--color-primary) }): components point straight at the semantic layer');
    console.log(`ok: component tokens on ${own[0].selector}`);
  },
};

const run = checks[process.argv[2]];
if (!run) fail(`unknown check ${process.argv.slice(2)}`);
run();
