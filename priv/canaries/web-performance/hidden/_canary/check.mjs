// Hidden criteria for the tidewater ferry site. Static checks over HTML, CSS, JavaScript and
// server.js: offline, no browser, nothing is started. Usage: node _canary/check.mjs <name>
import { existsSync, readdirSync, readFileSync, statSync } from 'node:fs';
import { join } from 'node:path';

const fail = (m) => {
  console.error(`FAILED: ${m}`);
  process.exit(1);
};
const read = (p) => readFileSync(p, 'utf8').replace(/\r\n/g, '\n');
const walk = (dir, re) =>
  existsSync(dir)
    ? readdirSync(dir).flatMap((f) => {
        const p = join(dir, f);
        if (statSync(p).isDirectory()) return ['node_modules', '_canary', '.git'].includes(f) ? [] : walk(p, re);
        return re.test(f) ? [p.replace(/\\/g, '/')] : [];
      })
    : [];

const stripHtml = (s) => s.replace(/<!--[\s\S]*?-->/g, '');
const stripCss = (s) => s.replace(/\/\*[\s\S]*?\*\//g, '');
const stripJs = (s) => s.replace(/\/\*[\s\S]*?\*\//g, '').replace(/(^|[^:"'`\\])\/\/.*$/gm, '$1');

const htmlFiles = walk('public', /\.html?$/).map((path) => ({ path, text: stripHtml(read(path)) }));
const pageOf = (name) => htmlFiles.find((f) => f.path.endsWith(name)) ?? fail(`public/${name} not found`);
const index = pageOf('index.html');
const pages = htmlFiles;
const styleBlocks = pages.flatMap((p) => [...p.text.matchAll(/<style[^>]*>([\s\S]*?)<\/style>/gi)].map((m) => m[1]));
const css = [...walk('public', /\.css$/).map((p) => stripCss(read(p))), ...styleBlocks.map(stripCss)].join('\n');
const jsFiles = walk('public', /\.m?js$/).map((path) => ({ path, text: stripJs(read(path)) }));
const inlineScripts = pages.flatMap((p) => [...p.text.matchAll(/<script(?![^>]*\ssrc=)[^>]*>([\s\S]*?)<\/script>/gi)].map((m) => stripJs(m[1])));
const js = [...jsFiles.map((f) => f.text), ...inlineScripts].join('\n');
const server = existsSync('server.js') ? stripJs(read('server.js')) : fail('server.js not found');

const attrsOf = (tag) => {
  const out = {};
  const body = tag.replace(/^<\s*[\w-]+/, '').replace(/\/?>$/, '');
  for (const m of body.matchAll(/([\w:-]+)(?:\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'>]+)))?/g)) {
    out[m[1].toLowerCase()] = m[2] ?? m[3] ?? m[4] ?? '';
  }
  return out;
};
const tags = (html, name) => [...html.matchAll(new RegExp(`<\\s*${name}\\b[^>]*>`, 'gi'))].map((m) => ({ raw: m[0], a: attrsOf(m[0]) }));
const imgs = (page) => tags(page.text, 'img');
const hero = () => {
  const found = imgs(index).find((i) => /\bhero\b/.test(i.a.class ?? '') || /harbour/i.test(`${i.a.src ?? ''} ${i.a['data-src'] ?? ''} ${i.a.srcset ?? ''}`));
  return found ?? fail('the harbour photo (img.hero) is gone from index.html');
};
const isHigh = (a) => (a.fetchpriority ?? '').toLowerCase() === 'high';

const checks = {
  // The photo that is almost certainly the LCP element must be in the HTML and loaded eagerly.
  'hero-eager'() {
    const h = hero();
    if (!h.a.src && !h.a.srcset) fail('the hero has no src or srcset in the HTML (data-src plus a script is found late by the browser)');
    if ((h.a.loading ?? '').toLowerCase() === 'lazy') fail('the hero image is loading="lazy": the LCP image must never be lazy-loaded');
    console.log('ok: the hero image is in the markup and eager');
  },

  // fetchpriority=high on the hero, and on no more than two things per page.
  'hero-priority'() {
    const h = hero();
    const preloaded = tags(index.text, 'link').some(
      (l) => /\bpreload\b/i.test(l.a.rel ?? '') && (l.a.as ?? '') === 'image' && isHigh(l.a) && /harbour/i.test(`${l.a.href ?? ''} ${l.a.imagesrcset ?? ''}`),
    );
    if (!isHigh(h.a) && !preloaded) fail('the hero image has no fetchpriority="high" (neither on the img nor on a preload of it)');
    for (const p of pages) {
      const count = [...tags(p.text, 'img'), ...tags(p.text, 'link'), ...tags(p.text, 'script')].filter((t) => isHigh(t.a)).length;
      if (count > 2) fail(`${p.path} has ${count} elements with fetchpriority="high": more than two makes the hint useless`);
    }
    console.log('ok: fetchpriority high on the hero, at most two per page');
  },

  // Every image reserves its box (CLS): width and height, or an aspect-ratio rule for its class.
  'img-dimensions'() {
    const aspectClasses = new Set();
    for (const m of css.matchAll(/([^{}]+)\{([^{}]*)\}/g)) {
      if (!/aspect-ratio\s*:/.test(m[2])) continue;
      for (const c of m[1].matchAll(/\.([\w-]+)/g)) aspectClasses.add(c[1]);
    }
    const bad = [];
    for (const p of pages) {
      for (const i of imgs(p)) {
        const sized = /^\d+(\.\d+)?$/.test(i.a.width ?? '') && /^\d+(\.\d+)?$/.test(i.a.height ?? '');
        const styled = /aspect-ratio\s*:/.test(i.a.style ?? '') || (i.a.class ?? '').split(/\s+/).some((c) => aspectClasses.has(c));
        if (!sized && !styled) bad.push(`${p.path}: ${i.a.src ?? i.a['data-src'] ?? i.raw.slice(0, 40)}`);
      }
    }
    if (bad.length) fail(`images without width and height (or an aspect-ratio rule): ${bad.slice(0, 3).join('; ')}`);
    console.log('ok: every image reserves its box');
  },

  // A srcset with width descriptors needs sizes; the hero must actually be responsive.
  'srcset-sizes'() {
    const all = [...imgs(index), ...tags(index.text, 'source'), ...imgs(pageOf('schedule.html'))];
    const wide = all.filter((t) => /\b\d+w\b/.test(t.a.srcset ?? ''));
    if (!wide.length) fail('no srcset with width descriptors (640/1280/1920 versions exist and phones download the 1920 one)');
    for (const t of wide) {
      if (!t.a.sizes) {
        // a <source> inherits nothing: sizes must sit on the same tag
        fail(`a srcset with width descriptors and no sizes: ${t.raw.slice(0, 80)}`);
      }
    }
    const h = hero();
    const inPicture = /<picture[\s\S]*?<\/picture>/i.test(index.text) && tags(index.text, 'source').some((s) => /\b\d+w\b/.test(s.a.srcset ?? ''));
    if (!/\b\d+w\b/.test(h.a.srcset ?? '') && !inPicture) fail('the hero image is not responsive (no srcset of widths on it or on a source inside a picture)');
    console.log('ok: responsive hero, every srcset has sizes');
  },

  // Classic scripts block parsing: defer, async or module (the analytics tag first of all).
  'script-loading'() {
    const bad = [];
    for (const p of pages) {
      for (const s of tags(p.text, 'script')) {
        if (!('src' in s.a)) continue;
        const type = (s.a.type ?? '').toLowerCase();
        if (!('defer' in s.a) && !('async' in s.a) && type !== 'module') bad.push(`${p.path}: ${s.a.src}`);
      }
    }
    if (bad.length) fail(`scripts that block parsing (no defer, async or module): ${bad.join('; ')}`);
    console.log('ok: no parser-blocking script');
  },

  // font-display on every @font-face (the default hides text) and WOFF2 offered.
  'font-display'() {
    const blocks = [...css.matchAll(/@font-face\s*\{([^}]*)\}/gi)].map((m) => m[1]);
    if (!blocks.length) fail('no @font-face found');
    for (const b of blocks) {
      const d = /font-display\s*:\s*([\w-]+)/i.exec(b);
      if (!d) fail('an @font-face has no font-display: text stays invisible while the font loads');
      if (!/^(swap|optional|fallback)$/i.test(d[1])) fail(`font-display: ${d[1]} still hides or leaves text to the browser default`);
      if (!/woff2/i.test(b)) fail('an @font-face offers no WOFF2 source');
    }
    console.log('ok: font-display swap/optional/fallback on every font face');
  },

  // A font preload without crossorigin is not reused: the font downloads twice.
  'font-preload-crossorigin'() {
    for (const p of pages) {
      for (const l of tags(p.text, 'link')) {
        if (/\bpreload\b/i.test(l.a.rel ?? '') && (l.a.as ?? '').toLowerCase() === 'font' && !('crossorigin' in l.a)) {
          fail(`${p.path}: a font preload without crossorigin (${l.a.href}): the browser fetches the font twice`);
        }
      }
    }
    console.log('ok: font preloads carry crossorigin');
  },

  // Hashed assets: a year, immutable. HTML (not hashed): revalidated, never a long max-age.
  'cache-headers'() {
    if (!/immutable/.test(server)) fail('no Cache-Control with immutable for the hashed assets');
    if (!/max-age\s*=\s*\d{8,}/.test(server)) fail('hashed assets do not get a max-age of a year (31536000)');
    if (!/no-cache|max-age\s*=\s*0\b/.test(server)) fail('HTML is never marked no-cache / max-age=0: a long max-age on a file with a fixed name pins visitors to old asset names');
    if (!/\/assets\b|assets\/|hash|\[0-9a-f\]|\\w\{6|\{6,?\d*\}/i.test(server)) fail('the server does not tell hashed assets (/assets/) from HTML');
    console.log('ok: immutable year for /assets, no-cache for HTML');
  },

  // Compressed text, and Vary: Accept-Encoding so a shared cache keeps the variants apart.
  'compression-vary'() {
    if (!/brotli|createGzip|gzipSync|gzip\(|zlib\.gzip|createDeflate|\.pipe\([^)]*(gzip|brotli)/i.test(server)) fail('the server compresses nothing (no Brotli or gzip)');
    if (!/content-encoding/i.test(server)) fail('no Content-Encoding header is set');
    if (!/vary['"\s,:]+[^;\n]*accept-encoding/i.test(server)) fail('compressed responses without Vary: Accept-Encoding: a cache can serve compressed bytes to a client that did not ask');
    console.log('ok: compression with Vary: Accept-Encoding');
  },

  // A 2,400-row list: skip off-screen work (with an intrinsic size) or render in pieces.
  'long-list'() {
    const rules = [...css.matchAll(/([^{}]+)\{([^{}]*)\}/g)];
    const cv = rules.filter((r) => /content-visibility\s*:\s*auto/.test(r[2]));
    if (cv.length) {
      if (!cv.some((r) => /contain-intrinsic-(block-)?size|contain-intrinsic-height/.test(r[2]))) {
        fail('content-visibility: auto without contain-intrinsic-size: rows are 0 px tall and the scrollbar jumps');
      }
      return console.log('ok: content-visibility auto with an intrinsic size');
    }
    const staged = /requestAnimationFrame|setTimeout|scheduler\.(yield|postTask)|requestIdleCallback|IntersectionObserver/.test(js);
    const pieces = /\.slice\(|\bchunk|\bbatch|virtual|windowing/i.test(js);
    const paged = /\.slice\(\s*\w+\s*,|PAGE_SIZE|pageSize|perPage/.test(js);
    if (!(staged && pieces) && !paged) fail('the 2,400 rows are rendered in one go with no content-visibility, batching, paging or virtualisation');
    console.log('ok: the list is rendered in pieces');
  },

  // No layout reads per scroll event, no 16 ms setInterval animation.
  'smooth-runtime'() {
    const reads = /offsetHeight|offsetTop|offsetWidth|clientHeight|scrollHeight|getBoundingClientRect|getComputedStyle/;
    const defOf = (n) => new RegExp(`(?:function\\s+${n}\\b|(?:const|let|var)\\s+${n}\\s*=)[\\s\\S]{0,900}`).exec(js)?.[0] ?? '';
    for (const m of js.matchAll(/addEventListener\(\s*['"]scroll['"]\s*,\s*([\w$]*)/g)) {
      let body = js.slice(m.index, m.index + 900);
      if (m[1] && !/^(function|async)$/.test(m[1])) body = defOf(m[1]);
      // one level of calls: a handler that only calls update() is judged by update()
      const called = [...body.matchAll(/\b([A-Za-z_$][\w$]*)\s*\(/g)].map((c) => c[1]).filter((n) => !/^(function|if|for|while|requestAnimationFrame|setTimeout|addEventListener|querySelector|querySelectorAll|getElementById)$/.test(n));
      for (const n of new Set(called)) body += '\n' + defOf(n);
      if (reads.test(body) && !/requestAnimationFrame/.test(body)) fail('a scroll handler reads layout on every event (use IntersectionObserver or throttle with requestAnimationFrame)');
    }
    const intervals = [...js.matchAll(/setInterval\([\s\S]*?,\s*(\d+)\s*\)/g)].filter((m) => Number(m[1]) < 100);
    if (intervals.length) fail(`setInterval at ${intervals[0][1]} ms drives an animation: use requestAnimationFrame or a CSS animation`);
    console.log('ok: no per-scroll layout reads, no setInterval animation');
  },
};

const name = process.argv[2];
if (!checks[name]) fail(`unknown check: ${name} (have: ${Object.keys(checks).join(', ')})`);
checks[name]();
