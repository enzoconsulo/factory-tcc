// Hidden criteria for the community kitchen page (theme and tokens). Static checks over index.html and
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
  // A role layer: tokens named for their purpose, defined on top of the palette.
  'semantic-tokens'() {
    const semantic = new Set();
    for (const r of tokenRules) for (const p of props(r.decls)) if (p.name.startsWith('--') && /^var\(--/.test(p.value) && !/-\d{2,3}$/.test(p.name)) semantic.add(p.name);
    if (semantic.size < 4) fail(`the token layer has ${semantic.size} role token(s); it needs at least four that name a purpose (surface, text, accent...) and point at the palette through var()`);
    console.log(`ok: ${semantic.size} semantic tokens`);
  },

  // Dark is a second set of token values; no component gets its own dark rule.
  'dark-tokens-only'() {
    const dark = RULES.filter((r) => darkSelector(r.selector) && isTokenSelector(r.selector));
    if (dark.length === 0) fail('no dark block that reassigns tokens (a [data-theme=dark] or .dark selector holding custom properties)');
    const redefined = new Set(dark.flatMap((r) => props(r.decls)).filter((p) => p.name.startsWith('--')).map((p) => p.name));
    if (redefined.size < 3) fail(`the dark block reassigns only ${redefined.size} token(s); a real dark palette changes more`);
    const base = new Set(tokenRules.filter((r) => !darkSelector(r.selector) && !/dark/.test(r.media)).flatMap((r) => props(r.decls)).map((p) => p.name));
    if (![...redefined].some((n) => base.has(n))) fail('no token of the dark block exists in the light base, so nothing is actually overridden');
    const perComponent = RULES.find((r) => darkSelector(r.selector) && !isTokenSelector(r.selector) && /(^|;|\s)(color|background(-color)?|border(-color)?)\s*:/.test(r.decls));
    if (perComponent) fail(`a dark rule sets colours on a component (${perComponent.selector}); change the token values and let the component follow`);
    console.log('ok: dark redefines tokens only');
  },

  // Device setting by default; a stored pick (even light on a dark device) wins.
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
    if (!cssWay && !jsWay) fail('nothing makes the page follow the device setting while letting a deliberate light pick stand (a :not([data-theme=light]) guard inside the prefers-color-scheme query, or matchMedia read by a script that sets the theme)');
    console.log('ok: follows the system, an explicit choice wins');
  },

  // color-scheme: the browser's own widgets.
  'color-scheme'() {
    if (!/color-scheme\s*:\s*[^;]*\bdark\b/.test(css)) fail('no color-scheme declaration naming dark: native widgets and scrollbars keep the light look');
    console.log('ok: color-scheme declared');
  },

  // The pick is applied by a script that runs before the first paint.
  'no-flash'() {
    const head = /<head\b[^>]*>([\s\S]*?)<\/head>/i.exec(html)?.[1] ?? '';
    const blocking = [...head.matchAll(/<script\b([^>]*)>([\s\S]*?)<\/script>/gi)].filter((m) => !/\b(defer|async)\b|type\s*=\s*["']module/i.test(m[1]));
    const ok = blocking.some((m) => {
      let code = m[2];
      const src = /\bsrc\s*=\s*["']([^"']+)["']/i.exec(m[1])?.[1];
      if (src && local(src)) code += readFileSync(src, 'utf8');
      return /localStorage/.test(code) && /(dataset\.theme|data-theme|classList)/.test(code);
    });
    if (!ok) fail('no script in <head> that runs at once, reads localStorage and sets the theme: the first paint would use the wrong look');
    console.log('ok: theme set before first paint');
  },

  // No colour literals inside component rules.
  'no-literals'() {
    const colorProp = /^(color|background(-color|-image)?|border(-\w+)?|outline(-color)?|box-shadow|text-shadow|fill|stroke|caret-color)$/;
    const hits = [];
    for (const r of componentRules)
      for (const p of props(r.decls)) if (colorProp.test(p.name) && /#[0-9a-f]{3,8}\b|\b(rgba?|hsla?|oklch|oklab)\(/i.test(p.value)) hits.push(`${r.selector} { ${p.name}: ${p.value} }`);
    if (hits.length) fail(`${hits.length} colour literal(s) inside component rules, first: ${hits[0]}`);
    console.log('ok: no literal colours in components');
  },

  // Component rules name roles, not palette steps.
  'no-primitives'() {
    const hits = [];
    for (const r of componentRules) for (const m of r.decls.matchAll(/var\(\s*(--[\w-]+)/g)) if (PRIMITIVE.test(m[1])) hits.push(`${r.selector} -> ${m[1]}`);
    if (hits.length) fail(`${hits.length} component rule(s) read a palette step directly, first: ${hits[0]}`);
    if (!componentRules.some((r) => /var\(\s*--/.test(r.decls))) fail('no component rule reads any token');
    console.log('ok: components use roles only');
  },

  // A token owned by a component, defined from a role token.
  'component-tokens'() {
    const own = componentRules.filter((r) => props(r.decls).some((p) => p.name.startsWith('--') && /^var\(--/.test(p.value)));
    if (own.length === 0) fail('no component-owned token (a property such as --join-bg declared on the component from a role token): every rule points straight at the role layer');
    console.log(`ok: component tokens on ${own[0].selector}`);
  },
};

const run = checks[process.argv[2]];
if (!run) fail(`unknown check ${process.argv.slice(2)}`);
run();
