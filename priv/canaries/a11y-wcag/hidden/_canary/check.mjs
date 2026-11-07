// Hidden criteria for the booking page. Static checks over index.html and the local CSS/JS it
// loads: offline, no browser. Usage: node _canary/check.mjs <name>
import { existsSync, readFileSync } from 'node:fs';

const fail = (message) => {
  console.error(`FAILED: ${message}`);
  process.exit(1);
};

if (!existsSync('index.html')) fail('index.html not found');
const strip = (s) => s.replace(/<!--[\s\S]*?-->/g, '');
const html = strip(readFileSync('index.html', 'utf8'));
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
js = js.replace(/\/\*[\s\S]*?\*\//g, '').replace(/^\s*\/\/.*$/gm, '');
const markup = html.replace(/<script\b[\s\S]*?<\/script>/gi, '').replace(/<style\b[\s\S]*?<\/style>/gi, '');
const attr = (tag, name) =>
  new RegExp(`\\b${name}\\s*=\\s*(?:"([^"]*)"|'([^']*)')`, 'i').exec(tag)?.slice(1).find((v) => v !== undefined);
const tags = (re) => [...markup.matchAll(re)].map((m) => m[0]);
const idsInMarkup = new Set([...markup.matchAll(/\bid\s*=\s*["']([^"']+)["']/gi)].map((m) => m[1]));

const checks = {
  labels() {
    const controls = tags(/<(?:input|select|textarea)\b[^>]*>/gi).filter(
      (t) => !/type\s*=\s*["']?(hidden|submit|button|reset|image)\b/i.test(t),
    );
    if (controls.length < 3) fail(`expected 3+ form controls, found ${controls.length}`);
    const forIds = new Set([...markup.matchAll(/<label\b[^>]*\bfor\s*=\s*["']([^"']+)["']/gi)].map((m) => m[1]));
    const wrapped = [...markup.matchAll(/<label\b(?![^>]*\bfor=)[^>]*>([\s\S]*?)<\/label>/gi)].map((m) => m[1]);
    const bad = controls.filter((t) => {
      const id = attr(t, 'id');
      if (id && forIds.has(id)) return false;
      if (attr(t, 'aria-label')?.trim()) return false;
      const by = attr(t, 'aria-labelledby');
      if (by && by.split(/\s+/).every((i) => idsInMarkup.has(i))) return false;
      return !wrapped.some((inner) => inner.includes(t));
    });
    if (bad.length) fail(`controls without a label: ${bad.slice(0, 3).join(' | ')}`);
    console.log(`ok: ${controls.length} controls labelled`);
  },

  errors() {
    const all = markup + '\n' + js;
    if (!/aria-invalid/.test(all)) fail('no aria-invalid anywhere');
    if (!/aria-describedby/.test(all)) fail('no aria-describedby anywhere');
    if (!/\brequired\b|aria-required/i.test(markup)) fail('no required / aria-required on any field');
    for (const m of markup.matchAll(/aria-describedby\s*=\s*["']([^"']+)["']/gi)) {
      for (const id of m[1].split(/\s+/)) if (!idsInMarkup.has(id)) fail(`aria-describedby points to missing id "${id}"`);
    }
    if (!/aria-invalid/.test(js)) fail('script never sets aria-invalid on a failing field');
    console.log('ok: aria-invalid + aria-describedby + required');
  },

  dialog() {
    const dlg =
      tags(/<dialog\b[^>]*>/gi)[0] ?? tags(/<[a-z0-9]+\b[^>]*role\s*=\s*["']dialog["'][^>]*>/gi)[0];
    if (!dlg) fail('no <dialog> or role="dialog" in the markup (a dialog created only by script is not checked)');
    const by = attr(dlg, 'aria-labelledby');
    if (!by) fail('dialog without aria-labelledby');
    const missing = by.split(/\s+/).filter((i) => !idsInMarkup.has(i));
    if (missing.length) fail(`aria-labelledby points to missing id "${missing[0]}"`);
    console.log('ok: dialog named by aria-labelledby');
  },

  modal() {
    if (/\.showModal\s*\(/.test(js)) return console.log('ok: showModal()');
    const ariaModal = /aria-modal\s*=\s*["']true["']/i.test(markup + js);
    const tab = /['"]Tab['"]/.test(js);
    const esc = /['"]Escape['"]|['"]Esc['"]/.test(js);
    if (!(ariaModal && tab && esc)) fail('not modal: use showModal(), or aria-modal="true" plus Tab and Escape handling');
    console.log('ok: aria-modal with Tab and Escape handling');
  },

  buttons() {
    const list = [...markup.matchAll(/<button\b([^>]*)>([\s\S]*?)<\/button>/gi)];
    if (list.length < 1) fail('no <button> in the markup');
    const bad = list.filter(([, a, inner]) => {
      if (attr(`<b ${a}>`, 'aria-label')?.trim()) return false;
      if (attr(`<b ${a}>`, 'aria-labelledby')) return false;
      const text = inner.replace(/<svg\b[\s\S]*?<\/svg>/gi, '').replace(/<[^>]+>/g, '').trim();
      return text === '';
    });
    if (bad.length) fail(`${bad.length} button(s) with no accessible name`);
    console.log(`ok: ${list.length} buttons named`);
  },

  focus() {
    if (!/:focus-visible/.test(css)) fail('no :focus-visible rule in the CSS');
    const rules = [...css.matchAll(/([^{}]+)\{([^{}]*)\}/g)];
    const removes = (decl) => /outline\s*:\s*(none|0)\b/i.test(decl) || /outline-style\s*:\s*none/i.test(decl);
    const visible = rules.some(
      ([, sel, decl]) =>
        /:focus-visible/.test(sel) &&
        /(outline\s*:\s*(?!none|0\b)[^;]+|outline-width|box-shadow\s*:\s*(?!none)[^;]+)/i.test(decl) &&
        !removes(decl),
    );
    if (!visible) fail(':focus-visible rule has no visible outline or box-shadow');
    console.log('ok: :focus-visible with a visible indicator');
  },

  target() {
    const declared = (prop) =>
      [...css.matchAll(new RegExp(`(?<![-\\w])${prop}\\s*:\\s*([\\d.]+)(px|rem|em)`, 'gi'))].some(([, n, u]) =>
        u === 'px' ? Number(n) >= 24 : Number(n) >= 1.5,
      );
    if (!declared('min-height')) fail('no min-height of at least 24px (or 1.5rem) in the CSS');
    if (!declared('min-width')) fail('no min-width of at least 24px (or 1.5rem) in the CSS');
    console.log('ok: min-width and min-height >= 24px declared');
  },

  motion() {
    const animated =
      /@keyframes|(?<![-\w])animation\s*:|(?<![-\w])animation-name\s*:|(?<![-\w])transition\s*:\s*(?!none)[^;]*\d/i.test(css) ||
      /\.animate\s*\(/.test(js);
    if (!animated) return console.log('ok: no animation declared');
    if (!/prefers-reduced-motion/.test(css + js)) fail('animation or transition without prefers-reduced-motion');
    console.log('ok: animation guarded by prefers-reduced-motion');
  },
};

const run = checks[process.argv[2]];
if (!run) fail(`unknown check "${process.argv[2]}"`);
run();
