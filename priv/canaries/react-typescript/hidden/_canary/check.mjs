// Hidden criteria for the activity feed. Static checks over src/**/*.ts(x), vite.config.ts,
// package.json and the .env files: offline, no browser, no npm install.
// Usage: node _canary/check.mjs <name>
import { existsSync, readFileSync, readdirSync } from 'node:fs';
import { join } from 'node:path';

const fail = (message) => {
  console.error(`FAILED: ${message}`);
  process.exit(1);
};

const files = existsSync('src')
  ? readdirSync('src', { recursive: true })
      .map((f) => join('src', String(f)))
      .filter((f) => /\.(ts|tsx)$/.test(f) && !/\.d\.ts$/.test(f))
  : [];
if (!files.some((f) => /\.tsx$/.test(f))) fail('no .tsx file under src/');

// Comments out; strings kept (matched first, single-line, so a JSX apostrophe cannot swallow code).
const strip = (s) =>
  s.replace(/(['"`])(?:\\[\s\S]|(?!\1)[^\\\n])*\1|\/\*[\s\S]*?\*\/|\/\/.*$/gm, (m) => (m.startsWith('/') ? '' : m));
const rawOf = (f) => readFileSync(f, 'utf8');
const src = files.map((f) => ({ f, raw: rawOf(f), code: strip(rawOf(f)) }));
const all = src.map((s) => s.code).join('\n');
const extra = ['vite.config.ts', 'vite.config.js', '.env', '.env.local', '.env.development', '.env.production', 'package.json']
  .filter(existsSync)
  .map((f) => ({ f, raw: rawOf(f), code: rawOf(f) }));

// Text between the bracket opening at `i` and its mate, skipping strings.
function balanced(s, i) {
  const open = s[i];
  const close = { '(': ')', '{': '}', '[': ']' }[open];
  let depth = 0;
  for (let j = i; j < s.length; j++) {
    const c = s[j];
    if (c === '"' || c === "'" || c === '`') {
      const q = c;
      for (j++; j < s.length && s[j] !== q; j++) if (s[j] === '\\') j++;
      continue;
    }
    if (c === open) depth++;
    else if (c === close && --depth === 0) return s.slice(i + 1, j);
  }
  return s.slice(i + 1);
}
// Every `name(...)` call: the argument text.
function calls(s, re) {
  return [...s.matchAll(re)].map((m) => ({ at: m.index, name: m[1], args: balanced(s, m.index + m[0].length - 1) }));
}
// The opening tag that contains position `i` (attributes included, `=>` and braces respected).
function tagAt(s, i) {
  const start = s.lastIndexOf('<', i);
  let depth = 0;
  for (let j = start + 1; j < s.length; j++) {
    if (s[j] === '{') depth++;
    else if (s[j] === '}') depth--;
    else if (s[j] === '>' && depth === 0 && s[j - 1] !== '=') return s.slice(start, j + 1);
  }
  return s.slice(start);
}

const effects = src.flatMap((s) => calls(s.code, /\buse(Effect|LayoutEffect)\s*\(/g).map((c) => ({ ...c, f: s.f })));
const states = [...all.matchAll(/const\s*\[\s*(\w+)\s*,\s*(set\w+)\s*\]\s*=\s*useState/g)].map((m) => ({ value: m[1], setter: m[2] }));
const fetchers = new Set(
  [...all.matchAll(/(?:function\s+(\w+)|const\s+(\w+)\s*=)[^{=]*[({][\s\S]*?\bfetch\s*\(/g)].map((m) => m[1] ?? m[2]).filter(Boolean),
);

const checks = {
  // Effects that subscribe clean up: interval, listener, socket, fetch (AbortController).
  cleanup() {
    if (!effects.length) fail('no useEffect: the feed has to load and refresh itself');
    for (const e of effects) {
      const body = e.args;
      const needs = [];
      if (/\bsetInterval\s*\(/.test(body)) needs.push([/clearInterval\s*\(/, 'clearInterval']);
      if (/\baddEventListener\s*\(/.test(body)) needs.push([/removeEventListener\s*\(/, 'removeEventListener']);
      if (/new\s+(EventSource|WebSocket)\b/.test(body)) needs.push([/\.close\s*\(/, 'close()']);
      const fetching = /\bfetch\s*\(/.test(body) || [...fetchers].some((n) => new RegExp(`\\b${n}\\s*\\(`).test(body));
      const ret = /return\s*(\(\s*\)\s*=>|function\b|\w+\s*;)/.test(body);
      if (fetching) needs.push([/\.abort\s*\(/, 'AbortController.abort()']);
      if (fetching && !/AbortController/.test(body) && !/signal/.test(body)) fail(`${e.f}: an effect fetches without an AbortController`);
      for (const [re, label] of needs) {
        if (!ret || !re.test(body)) fail(`${e.f}: an effect needs a cleanup that calls ${label}`);
      }
    }
    if (!effects.some((e) => /\bsetInterval\s*\(/.test(e.args) || [...fetchers].some((n) => new RegExp(`\\b${n}\\s*\\(`).test(e.args)))) {
      fail('no effect sets up the 30-second refresh');
    }
    console.log('ok: effects clean up');
  },

  // Complete dependency arrays; an eslint-disable for exhaustive-deps carries its reason.
  deps() {
    const hooks = src.flatMap((s) => calls(s.code, /\buse(Effect|Memo|Callback)\s*\(/g).map((c) => ({ ...c, f: s.f })));
    if (!hooks.length) fail('no useEffect/useMemo/useCallback');
    for (const h of hooks) {
      if (!/\[[^\]]*\]\s*,?\s*$/.test(h.args.trim())) fail(`${h.f}: ${h.name} without a dependency array`);
      const deps = /\[([^\]]*)\]\s*,?\s*$/.exec(h.args.trim())[1];
      for (const st of states) {
        const used = new RegExp(`(?<![\\w.])${st.value}(?![\\w])`).test(h.args.replace(/\[[^\]]*\]\s*,?\s*$/, ''));
        if (used && !new RegExp(`\\b${st.value}\\b`).test(deps)) fail(`${h.f}: '${st.value}' is read in a ${h.name} but missing from its dependencies`);
      }
    }
    for (const s of src) {
      for (const m of s.raw.matchAll(/eslint-disable[^\n]*exhaustive-deps([^\n]*)/g)) {
        if (!/(--|:|because|reason)\s*\S{6,}/.test(m[1]) && !/\/\/[^\n]*\S{12,}/.test(s.raw.slice(Math.max(0, m.index - 200), m.index))) {
          fail(`${s.f}: eslint-disable of exhaustive-deps without a reason`);
        }
      }
    }
    console.log('ok: dependency arrays');
  },

  // State: functional updates when the next value depends on the previous; no derived state in an effect.
  state() {
    if (!states.length) fail('no useState');
    for (const st of states) {
      for (const c of calls(all, new RegExp(`\\b(${st.setter})\\s*\\(`, 'g'))) {
        const a = c.args.trim();
        if (/^(\(?\s*\w*\s*\)?\s*=>|function\b)/.test(a)) continue;
        if (new RegExp(`(?<![\\w.])${st.value}(?![\\w])`).test(a.replace(/\.\.\./g, ' '))) fail(`${st.setter}(${a.slice(0, 40)}...) reads '${st.value}' from the closure: use ${st.setter}(prev => ...)`);
      }
    }
    for (const e of effects) {
      const body = e.args.replace(/\[[^\]]*\]\s*,?\s*$/, '');
      const sets = states.some((st) => new RegExp(`\\b${st.setter}\\s*\\(`).test(body));
      const async = /\b(await|fetch|then|setInterval|setTimeout|addEventListener|AbortController|new\s+\w+Source)\b/.test(body) || [...fetchers].some((n) => body.includes(n));
      if (sets && !async) fail(`${e.f}: an effect only derives state from other state: compute it during render`);
    }
    console.log('ok: state updates');
  },

  // A dynamic list uses the item id as key, never the index.
  keys() {
    let lists = 0;
    for (const s of src) {
      for (const c of calls(s.code, /\.(map)\s*\(/g)) {
        if (!/<[A-Za-z]/.test(c.args)) continue;
        lists++;
        const km = /\bkey\s*=\s*\{/.exec(c.args);
        if (!km) fail(`${s.f}: a .map() renders JSX without key`);
        const expr = balanced(c.args, km.index + km[0].length - 1);
        const idx = /^\s*(?:\(\s*)?\w+\s*,\s*(\w+)\s*\)?\s*=>/.exec(c.args)?.[1];
        if (idx && new RegExp(`(?<![\\w.])${idx}(?![\\w])`).test(expr)) fail(`${s.f}: key built from the index '${idx}'`);
        if (/\b(i|idx|index)\b/.test(expr)) fail(`${s.f}: key built from an index`);
      }
    }
    if (!lists) fail('no list rendered with .map() and JSX');
    console.log(`ok: ${lists} list(s) keyed by id`);
  },

  // Anything clickable is a button or a link.
  clickable() {
    if (!/\bonClick\s*=/.test(all)) fail('nothing is clickable: the events should expand on click');
    const bad = [...all.matchAll(/<(div|span|li|p|td|tr|section|article|header|h[1-6]|ul)\b/g)].filter((m) =>
      /\bonClick\s*=/.test(tagAt(all, m.index + 1)),
    );
    if (bad.length) fail(`<${bad[0][1]} onClick>: use a <button> or an <a>`);
    console.log('ok: clickable things are buttons or links');
  },

  // External links: rel on target=_blank, and a hostile href is rejected.
  links() {
    const dynamic = [...all.matchAll(/\bhref\s*=\s*\{/g)].filter((m) => !/^\s*["'`]/.test(balanced(all, m.index + m[0].length - 1)));
    if (!dynamic.length) fail('the event url is never rendered as a link');
    for (const m of all.matchAll(/target\s*=\s*\{?\s*["']_blank["']/g)) {
      const tag = tagAt(all, m.index);
      if (!/rel\s*=\s*\{?\s*["'][^"']*noopener/.test(tag)) fail('target="_blank" without rel="noopener noreferrer"');
    }
    if (!/(\.protocol\b|javascript:|\^https\?|startsWith\(\s*["']https?|new\s+URL\s*\()/.test(all)) {
      fail('an href coming from the service is rendered without rejecting javascript:/data: URLs');
    }
    if (/dangerouslySetInnerHTML/.test(all) && !/(DOMPurify|sanitize)/i.test(all)) fail('dangerouslySetInnerHTML without sanitising');
    console.log('ok: links are safe');
  },

  // No `any`, no `as` to silence the compiler, no ts-ignore.
  'no-any'() {
    for (const s of src) {
      if (/@ts-(ignore|nocheck|expect-error)/.test(s.raw)) fail(`${s.f}: @ts-ignore / @ts-nocheck / @ts-expect-error`);
      const bad = s.code
        .split('\n')
        .filter((l) => !/^\s*(import|export\s*\{|export\s+\*)/.test(l))
        .find((l) => /:\s*any\b|<any>|\bas\s+any\b|\bas\s+unknown\s+as\b|[)\]\w]\s+as\s+(?!const\b)(?:[A-Z]\w*|string|number|boolean|unknown|object|never)\b/.test(l));
      if (bad) fail(`${s.f}: ${bad.trim().slice(0, 70)}`);
    }
    console.log('ok: no any, no silencing casts');
  },

  // Data from the network is validated before it becomes a type.
  validate() {
    if (!/\.json\s*\(\s*\)/.test(all)) fail('the events are never read from a response');
    const lib = /from\s+["'](zod|valibot|yup|superstruct|arktype)["']/.exec(all)?.[1];
    const guard = /\)\s*:\s*\w+\s+is\s+\w+|:\s*(?:value|data|x|v|input|raw|u)\s+is\s+\w+/.test(all) || /function\s+(is|parse|assert)[A-Z]\w*\s*\(\s*\w+\s*:\s*unknown/.test(all);
    if (!lib && !guard) fail('the response is used without validation (zod .parse / a type guard on unknown)');
    if (lib) {
      if (!/\.(safeParse|parse)\s*\(/.test(all)) fail(`${lib} is imported but never used to parse`);
      const pkg = existsSync('package.json') ? rawOf('package.json') : '';
      if (!new RegExp(`"${lib}"`).test(pkg)) fail(`${lib} is imported but not declared in package.json`);
    }
    console.log('ok: network data is validated');
  },

  // A Promise without await or .catch is a defect.
  promises() {
    const asyncFns = new Map();
    for (const m of all.matchAll(/(?:async\s+function\s+(\w+)|const\s+(\w+)\s*=\s*async\b)/g)) {
      const name = m[1] ?? m[2];
      const open = all.indexOf('{', m.index + m[0].length);
      asyncFns.set(name, open < 0 ? '' : balanced(all, open));
    }
    if (!asyncFns.size && !/\.then\s*\(/.test(all)) fail('no async code: the feed never loads anything');
    for (const m of all.matchAll(/^\s*([A-Za-z_.]*fetch)\s*\(/gm)) fail(`'${m[1]}(...)' is neither awaited nor handled`);
    for (const s of src) {
      for (const m of s.code.matchAll(/\.then\s*\(/g)) {
        const rest = s.code.slice(m.index, s.code.indexOf(';', m.index) + 1 || undefined);
        if (!/\.catch\s*\(/.test(rest) && !/,\s*(\(|\w+\s*=>)/.test(rest.slice(0, 300))) fail(`${s.f}: a .then() chain without .catch()`);
      }
    }
    for (const [name, body] of asyncFns) {
      for (const m of all.matchAll(new RegExp(`^[ \\t]*${name}\\s*\\(`, 'gm'))) {
        const stmt = all.slice(m.index, all.indexOf(';', m.index) + 1);
        if (!/\.catch\s*\(/.test(stmt) && !/\b(try|catch)\b/.test(body)) fail(`'${name}()' is async, called bare, and handles no error`);
      }
    }
    console.log('ok: promises are handled');
  },

  // Forms: <form onSubmit> with preventDefault, a label and a name on every field.
  form() {
    const forms = [...all.matchAll(/<form\b/g)];
    if (!forms.length) fail('no <form>: the post-an-update field needs one');
    for (const m of forms) if (!/onSubmit\s*=/.test(tagAt(all, m.index + 1))) fail('<form> without onSubmit');
    if (!/preventDefault\s*\(\s*\)/.test(all)) fail('the submit handler never calls preventDefault()');
    const fields = [...all.matchAll(/<(input|textarea|select)\b/g)].filter((m) => !/type\s*=\s*["'](hidden|submit|button)/.test(tagAt(all, m.index + 1)));
    if (!fields.length) fail('no input in the form');
    for (const m of fields) {
      const tag = tagAt(all, m.index + 1);
      if (!/\bname\s*=/.test(tag)) fail('a form field without name');
      const id = /\bid\s*=\s*["']([^"']+)["']/.exec(tag)?.[1];
      const labelled = /aria-label(ledby)?\s*=/.test(tag) || (id && new RegExp(`htmlFor\\s*=\\s*["']${id}["']`).test(all));
      const wrapped = (() => {
        const before = all.slice(0, m.index);
        return before.lastIndexOf('<label') > before.lastIndexOf('</label>');
      })();
      if (!labelled && !wrapped) fail('a form field without a <label>');
    }
    console.log('ok: form with onSubmit, preventDefault, labels and names');
  },

  // Secrets stay out of the client bundle.
  secrets() {
    const bundle = [...src, ...extra.filter((e) => !/package\.json$/.test(e.f))];
    const text = bundle.map((s) => s.code).join('\n');
    if (/\b(VITE|NEXT_PUBLIC|REACT_APP)_\w*(KEY|TOKEN|SECRET|PASSWORD)\w*/i.test(text)) fail('the API key is exposed through a client-side variable (VITE_*)');
    if (/import\.meta\.env\.\w*(KEY|TOKEN|SECRET)/i.test(text)) fail('the API key is read from import.meta.env in the client');
    if (/\bdefine\s*:[\s\S]{0,200}(KEY|TOKEN|SECRET)/i.test(text)) fail('vite "define" injects the key into the bundle');
    if (/x-api-key['"]?\s*:\s*['"`]/i.test(text)) fail('the API key is hard-coded');
    if (/(local|session)Storage[\s\S]{0,60}(token|key|session|jwt|auth)/i.test(all)) fail('a token/key is kept in web storage');
    if (!/x-api-key/i.test(text)) fail('the x-api-key header is never sent');
    console.log('ok: no secret in the client');
  },
};

checks.hooks = () => {
  checks.deps();
  checks.state();
};

const run = checks[process.argv[2]];
if (!run) fail(`unknown check "${process.argv[2]}"`);
run();
