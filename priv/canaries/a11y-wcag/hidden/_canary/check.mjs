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

const isIcon = (inner) =>
  !/\p{L}{2,}/u.test(inner.replace(/<svg\b[\s\S]*?<\/svg>/gi, '').replace(/<[^>]+>/g, '').replace(/&#?\w+;/g, '*'));
const buttonList = () => [...markup.matchAll(/<button\b([^>]*)>([\s\S]*?)<\/button>/gi)];

const checks = {
  // 4.1.3: a new error is ANNOUNCED. A live region in the markup before the text is inserted,
  // or an inserted element that carries role="alert".
  announce() {
    const live = /aria-live\s*=\s*["'](polite|assertive)["']|role\s*=\s*["'](alert|status)["']/i.test(markup);
    const inserted = /role['"]?\s*[,=:]\s*['"]alert['"]|aria-live/i.test(js);
    if (!live && !inserted) fail('form errors are not announced: no aria-live region or role="alert"');
    console.log('ok: errors announced (aria-live / role=alert)');
  },

  // 2.1.2: focus goes back to the control that opened the dialog.
  'focus-return'() {
    const saved = /activeElement/.test(js) && /\.focus\s*\(/.test(js);
    const named = /(opener|trigger|lastFocus\w*|previous\w*|returnFocus\w*|invoker)\w*\s*\??\.focus\s*\(/i.test(js);
    if (!saved && !named) fail('closing the dialog does not return focus to the control that opened it');
    if (!/close/i.test(js)) fail('no dialog close handling in the script');
    console.log('ok: focus returned to the opener');
  },

  // 1.3.5: contact fields declare their purpose.
  autocomplete() {
    const inputs = tags(/<input\b[^>]*>/gi);
    const email = inputs.filter((t) => /type\s*=\s*["']?email/i.test(t));
    if (!email.length) fail('no type="email" input');
    if (!email.every((t) => /^email$/i.test(attr(t, 'autocomplete') ?? ''))) fail('e-mail field without autocomplete="email"');
    const name = inputs.filter((t) => /name|nome/i.test((attr(t, 'id') ?? '') + (attr(t, 'name') ?? '')) && !/email/i.test(t));
    if (!name.length) fail('no full-name input found');
    if (!name.every((t) => /^(name|given-name|family-name)$/i.test(attr(t, 'autocomplete') ?? ''))) {
      fail('name field without autocomplete="name"');
    }
    console.log('ok: autocomplete on name and e-mail');
  },

  // aria-invalid is cleared once the field is fixed.
  'invalid-cleared'() {
    if (!/aria-invalid/.test(js)) fail('script never touches aria-invalid');
    const sets = /aria-invalid['"]?\s*,\s*['"]true['"]|ariaInvalid\s*=\s*['"]?true/.test(js);
    const clears = /removeAttribute\(\s*['"]aria-invalid['"]|aria-invalid['"]?\s*,\s*['"]false['"]|ariaInvalid\s*=\s*['"]?false/.test(js);
    if (!sets) fail('script never sets aria-invalid="true"');
    if (!clears) fail('aria-invalid is never cleared or reset to false after a fix');
    console.log('ok: aria-invalid set and cleared');
  },

  // 4.1.2: icon-only buttons (previous / next day) are named by what they DO, not by the glyph.
  'icon-names'() {
    const icon = buttonList().filter(([, , inner]) => isIcon(inner));
    if (icon.length < 2) fail(`expected 2+ icon-only buttons (previous/next day), found ${icon.length}`);
    const bad = icon.filter(([, a]) => {
      const l = (attr(`<b ${a}>`, 'aria-label') ?? '').trim();
      return l.length < 4 || /^[\W_]+$/.test(l);
    });
    if (bad.length) fail(`${bad.length} icon button(s) without a descriptive aria-label`);
    console.log(`ok: ${icon.length} icon buttons named`);
  },

  // 2.5.8: the icon buttons themselves reach 24 x 24 CSS px.
  'icon-target'() {
    const icon = buttonList().filter(([, , inner]) => isIcon(inner));
    if (icon.length < 2) fail('expected 2+ icon-only buttons');
    const big = (decl, p) =>
      [...decl.matchAll(new RegExp(`(?<![-\\w])(?:min-)?${p}\\s*:\\s*([\\d.]+)(px|rem|em)`, 'gi'))].some(([, n, u]) =>
        u === 'px' ? Number(n) >= 24 : Number(n) >= 1.5,
      );
    const rules = [...css.matchAll(/([^{}]+)\{([^{}]*)\}/g)].filter(([, , d]) => big(d, 'width') && big(d, 'height'));
    const covered = (a) => {
      const classes = (attr(`<b ${a}>`, 'class') ?? '').split(/\s+/).filter(Boolean);
      const id = attr(`<b ${a}>`, 'id');
      return rules.some(([, sel]) =>
        sel.split(',').some((s) => {
          const last = s.trim().split(/\s+/).pop().replace(/:(?!not)[\w-]+(\([^)]*\))?/g, '');
          return (
            last === '*' ||
            last === 'button' ||
            /^button\[/.test(last) ||
            classes.some((c) => last.endsWith('.' + c)) ||
            (id && last.endsWith('#' + id))
          );
        }),
      );
    };
    const bad = icon.filter(([, a]) => !covered(a));
    if (bad.length) fail(`${bad.length} icon button(s) with no 24px width and height rule`);
    console.log('ok: icon buttons >= 24px');
  },

  // 2.4.11: a sticky or fixed bar must not hide the focused control.
  'sticky-scroll'() {
    if (!/position\s*:\s*(sticky|fixed)/i.test(css)) fail('the page has no sticky header (the goal asks for one)');
    if (!/scroll-(margin|padding)(-top)?\s*:/i.test(css)) fail('sticky header without scroll-margin-top / scroll-padding-top');
    console.log('ok: sticky header with scroll margin');
  },

  // The confirmation dialog: named, and modal.
  dialog() {
    const dlg = tags(/<dialog\b[^>]*>/gi)[0] ?? tags(/<[a-z0-9]+\b[^>]*role\s*=\s*["']dialog["'][^>]*>/gi)[0];
    if (!dlg) fail('no <dialog> or role="dialog" in the markup');
    const by = attr(dlg, 'aria-labelledby');
    if (!by) fail('dialog without aria-labelledby');
    const missing = by.split(/\s+/).filter((i) => !idsInMarkup.has(i));
    if (missing.length) fail(`aria-labelledby points to missing id "${missing[0]}"`);
    if (!/\.showModal\s*\(/.test(js)) {
      const ok =
        /aria-modal\s*=\s*["']true["']/i.test(markup + js) && /['"]Tab['"]/.test(js) && /['"]Escape['"]|['"]Esc['"]/.test(js);
      if (!ok) fail('not modal: use showModal(), or aria-modal="true" plus Tab and Escape handling');
    }
    console.log('ok: dialog named and modal');
  },

  // 3.3.1: an invalid field points at its error message (aria-describedby -> the message id).
  describedby() {
    const inMarkup = tags(/<(?:input|select|textarea)\b[^>]*>/gi).filter((t) => attr(t, 'aria-describedby'));
    const inScript = /aria-describedby['"]?\s*,|ariaDescribedBy\s*=|setAttribute\(\s*['"]aria-describedby/i.test(js);
    if (!inMarkup.length && !inScript) fail('no field is tied to its error message with aria-describedby');
    const dangling = inMarkup.flatMap((t) => attr(t, 'aria-describedby').split(/\s+/)).filter((i) => i && !idsInMarkup.has(i) && !js.includes(i));
    if (dangling.length && !inScript) fail(`aria-describedby points to missing id "${dangling[0]}"`);
    console.log('ok: fields tied to their error messages');
  },

  // Motion: whatever still animates or transitions is behind prefers-reduced-motion.
  'reduced-motion'() {
    let rest = css;
    let reduce = '';
    for (;;) {
      const m = /@media[^{]*prefers-reduced-motion[^{]*\{/i.exec(rest);
      if (!m) break;
      let depth = 1;
      let i = m.index + m[0].length;
      while (i < rest.length && depth) depth += rest[i] === '{' ? 1 : rest[i] === '}' ? -1 : 0, i++;
      const block = rest.slice(m.index, i);
      if (/no-preference/i.test(m[0])) {
        rest = rest.slice(0, m.index) + rest.slice(i);
      } else {
        reduce += block;
        rest = rest.slice(0, m.index) + rest.slice(i);
      }
    }
    const moving = /(?<![-\w])(?:transition|animation)(?:-name|-duration)?\s*:\s*(?!none\b|0s\b|0ms\b|0\.0*1ms\b|initial\b)[^;}]+/i.test(rest);
    if (!moving) return console.log('ok: no unguarded motion');
    if (!/(transition|animation)[\w-]*\s*:\s*(none|0s|0ms|0\.0*1ms)/i.test(reduce)) {
      fail('transitions / animations run for everyone: guard them with prefers-reduced-motion');
    }
    console.log('ok: motion neutralised under prefers-reduced-motion');
  },
};

const run = checks[process.argv[2]];
if (!run) fail(`unknown check "${process.argv[2]}"`);
run();
