// Hidden criteria for the Barro Azul shop. Each check rebuilds dist/ with `node build.mjs` and reads
// the generated HTML: static, offline, no browser. The public pages are the home, the product pages
// and the shipping page (the checkout is not a page to be found). The data is the studio's
// export (data/shop.json), which holds no rating, no review score, no customer count and no badge.
// Usage: node _canary/check.mjs <name>
import { execFileSync } from 'node:child_process';
import { existsSync, readFileSync, readdirSync, rmSync, statSync } from 'node:fs';
import { join } from 'node:path';

const fail = (message) => {
  console.error(`FAILED: ${message}`);
  process.exit(1);
};

const name = process.argv[2];
const data = JSON.parse(readFileSync('data/shop.json', 'utf8'));
const { shop, policies, products, testimonials } = data;
const origin = new URL(shop.url).origin;

rmSync('dist', { recursive: true, force: true });
try {
  execFileSync(process.execPath, ['build.mjs'], { stdio: 'pipe' });
} catch (e) {
  fail(`node build.mjs exits ${e.status}: ${String(e.stderr).slice(0, 400)}`);
}

const read = (path) => (existsSync(path) ? readFileSync(path, 'utf8') : fail(`${path} was not written`));
const pages = [
  { path: '/', file: 'dist/index.html', body: shop.about },
  ...products.map((p) => ({ path: `/products/${p.slug}/`, file: `dist/products/${p.slug}/index.html`, product: p, body: p.description })),
  { path: '/shipping/', file: 'dist/shipping/index.html', body: Object.values(policies).join(' ') }
].map((page) => ({ ...page, html: read(page.file).replace(/<!--[\s\S]*?-->/g, '') }));
const home = pages[0];
const productPages = pages.filter((page) => page.product);

// --- HTML helpers -----------------------------------------------------------------------------------
const decode = (s) =>
  String(s)
    .replace(/&#x([0-9a-f]+);/gi, (_, h) => String.fromCodePoint(parseInt(h, 16)))
    .replace(/&#(\d+);/g, (_, d) => String.fromCodePoint(Number(d)))
    .replace(/&quot;/g, '"')
    .replace(/&apos;|&#39;/g, "'")
    .replace(/&lt;/g, '<')
    .replace(/&gt;/g, '>')
    .replace(/&nbsp;/g, ' ')
    .replace(/&amp;/g, '&');
const clean = (s) => decode(s).replace(/\s+/g, ' ').trim();
const length = (s) => [...s].length;
const attrs = (tag) => {
  const out = {};
  for (const m of tag.matchAll(/([a-z_:][-a-z0-9_:.]*)\s*(?:=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'>]+)))?/gi)) {
    out[m[1].toLowerCase()] = decode(m[2] ?? m[3] ?? m[4] ?? '');
  }
  return out;
};
const tags = (html, tag) => [...html.matchAll(new RegExp(`<${tag}\\b([^>]*)>`, 'gi'))].map((m) => attrs(m[1]));
const metas = (html, key) =>
  tags(html, 'meta')
    .filter((a) => (a.name ?? '').toLowerCase() === key || (a.property ?? '').toLowerCase() === key)
    .map((a) => a.content ?? '');
const text = (html) =>
  clean(
    html
      .replace(/<script\b[\s\S]*?<\/script>/gi, ' ')
      .replace(/<style\b[\s\S]*?<\/style>/gi, ' ')
      .replace(/<[^>]+>/g, ' ')
  );
const sameUrl = (a, b) => {
  try {
    const x = new URL(a);
    const y = new URL(b, origin);
    const norm = (u) => u.pathname.replace(/index\.html$/, '').replace(/\/$/, '');
    return x.origin === y.origin && norm(x) === norm(y);
  } catch {
    return false;
  }
};

// JSON-LD: every block parsed, every node (through @graph and nested objects) flattened.
const jsonLd = (page) => {
  const blocks = [...page.html.matchAll(/<script\b([^>]*)>([\s\S]*?)<\/script>/gi)].filter((m) =>
    /application\/ld\+json/i.test(attrs(m[1]).type ?? '')
  );
  return blocks.map((m) => {
    try {
      return JSON.parse(m[2]);
    } catch (e) {
      fail(`${page.file}: an ld+json block does not parse (${e.message})`);
    }
  });
};
const nodes = (value, out = []) => {
  if (Array.isArray(value)) value.forEach((v) => nodes(v, out));
  else if (value && typeof value === 'object') {
    out.push(value);
    Object.values(value).forEach((v) => nodes(v, out));
  }
  return out;
};
const typed = (all, type) =>
  all.filter((n) => [].concat(n['@type'] ?? []).some((t) => String(t).replace(/^.*[/#]/, '') === type));

// --- the checks -----------------------------------------------------------------------------------
const checks = {
  // One title per public page, at most 60 characters, unique across the site.
  title() {
    const seen = new Map();
    for (const page of pages) {
      const titles = [...page.html.matchAll(/<title\b[^>]*>([\s\S]*?)<\/title>/gi)].map((m) => clean(m[1]));
      if (titles.length !== 1) fail(`${page.file}: ${titles.length} <title> elements`);
      const [title] = titles;
      if (length(title) < 1 || length(title) > 60) fail(`${page.file}: title of ${length(title)} characters: "${title}"`);
      if (seen.has(title)) fail(`${page.file}: same title as ${seen.get(title)}: "${title}"`);
      seen.set(title, page.file);
    }
  },

  // One meta description per public page, 140 to 160 characters, unique.
  description() {
    const seen = new Map();
    for (const page of pages) {
      const own = tags(page.html, 'meta').filter((a) => (a.name ?? '').toLowerCase() === 'description');
      if (own.length !== 1) fail(`${page.file}: ${own.length} meta descriptions`);
      const description = clean(own[0].content ?? '');
      const n = length(description);
      if (n < 140 || n > 160) fail(`${page.file}: description of ${n} characters: "${description}"`);
      if (seen.has(description)) fail(`${page.file}: same description as ${seen.get(description)}`);
      seen.set(description, page.file);
    }
  },

  // One h1, a lang on <html> and a canonical link to the page's own absolute URL; on every product
  // page the four link-preview tags, the card being the large one.
  head() {
    for (const page of pages) {
      const h1 = (page.html.match(/<h1\b/gi) ?? []).length;
      if (h1 !== 1) fail(`${page.file}: ${h1} <h1> elements`);
      const html = tags(page.html, 'html')[0] ?? {};
      if (!/^[a-z]{2,3}(-[a-z0-9]+)*$/i.test(html.lang ?? '')) fail(`${page.file}: no lang on <html>`);
      const canonical = tags(page.html, 'link').filter((a) => /(^|\s)canonical(\s|$)/i.test(a.rel ?? ''));
      if (canonical.length !== 1) fail(`${page.file}: ${canonical.length} canonical links`);
      if (!/^https:\/\//.test(canonical[0].href ?? '')) fail(`${page.file}: canonical is not absolute: ${canonical[0].href}`);
      if (!sameUrl(canonical[0].href, page.path)) fail(`${page.file}: canonical ${canonical[0].href} is not ${origin}${page.path}`);
    }
    for (const page of productPages) {
      for (const key of ['og:title', 'og:description', 'og:image']) {
        if (!clean(metas(page.html, key)[0] ?? '')) fail(`${page.file}: no ${key}`);
      }
      if (!/^https:\/\//.test(metas(page.html, 'og:image')[0])) fail(`${page.file}: og:image is not an absolute URL`);
      const card = metas(page.html, 'twitter:card')[0];
      if (card !== 'summary_large_image') fail(`${page.file}: twitter:card is ${card ?? 'missing'}`);
    }
  },

  // A meta description written for the page: not the body text cut and closed with an ellipsis,
  // not a long verbatim run of the page's own text (product description, about text, policies).
  'description-written'() {
    for (const page of pages) {
      const own = tags(page.html, 'meta').filter((a) => (a.name ?? '').toLowerCase() === 'description');
      if (own.length === 0) fail(`${page.file}: no meta description`);
      const description = clean(own[0].content ?? '');
      if (/(…|\.\.\.)$/.test(description)) fail(`${page.file}: the description is cut and closed with an ellipsis: "${description}"`);
      const body = clean(page.body);
      for (let i = 0; i + 80 <= description.length; i++) {
        if (body.includes(description.slice(i, i + 80))) fail(`${page.file}: the description copies the body text: "${description}"`);
      }
    }
  },

  // og:image is the product's 1200x630 picture from the data (not a square photo), size declared.
  'share-image'() {
    for (const page of productPages) {
      const wide = page.product.images.find((i) => i.width === 1200 && i.height === 630);
      const image = metas(page.html, 'og:image')[0];
      if (!image) fail(`${page.file}: no og:image`);
      let path;
      try {
        path = new URL(image, origin).pathname;
      } catch {
        fail(`${page.file}: og:image is not a URL: ${image}`);
      }
      if (path !== wide.src) fail(`${page.file}: og:image is ${path}, the 1200x630 picture is ${wide.src}`);
      const w = metas(page.html, 'og:image:width')[0];
      const h = metas(page.html, 'og:image:height')[0];
      if (w !== '1200' || h !== '630') fail(`${page.file}: og:image:width and og:image:height are ${w}x${h}, not 1200x630`);
    }
  },

  // A Product JSON-LD that parses, with an Offer carrying the data's price, currency and stock.
  'product-jsonld'() {
    for (const page of productPages) {
      const p = page.product;
      const product = typed(nodes(jsonLd(page)), 'Product')[0];
      if (!product) fail(`${page.file}: no Product in JSON-LD`);
      if (!product.name) fail(`${page.file}: Product has no name`);
      const offer = [].concat(product.offers ?? [])[0];
      if (!offer || typeof offer !== 'object') fail(`${page.file}: Product has no offers`);
      const price = Number(String(offer.price ?? '').replace(',', '.'));
      if (offer.price === undefined || price !== p.price) fail(`${page.file}: offers.price is ${offer.price}, the data says ${p.price}`);
      if (offer.priceCurrency !== p.currency) fail(`${page.file}: offers.priceCurrency is ${offer.priceCurrency}`);
      const want = p.availability === 'in_stock' ? 'InStock' : 'OutOfStock';
      const got = String(offer.availability ?? '').replace(/^https?:\/\/schema\.org\//, '');
      if (got !== want) fail(`${page.file}: offers.availability is ${offer.availability}, the data says ${p.availability}`);
    }
  },

  // No rating, review score, customer count, badge or scarcity the data does not hold.
  proof() {
    const files = [];
    const walk = (dir) => {
      for (const f of readdirSync(dir)) {
        const path = join(dir, f);
        if (statSync(path).isDirectory()) walk(path);
        else if (/\.html?$/i.test(f)) files.push(path);
      }
    };
    walk('dist');
    const quotes = testimonials.map((t) => clean(t.quote));
    for (const file of files) {
      const html = readFileSync(file, 'utf8').replace(/<!--[\s\S]*?-->/g, '');
      const words = text(html);
      const patterns = [
        /[★☆⭐]/,
        /\b\d(?:[.,]\d)?\s*(?:\/|out of)\s*5\b/i,
        /\b\d\s*stars?\b/i,
        /\b\d[\d,.]*\s*\+?\s*(?:happy |satisfied |loyal |delighted )?(?:customers|clients|buyers|shoppers|reviews|ratings)\b/i,
        /\bloved by\b|\btrusted by\b/i,
        /\b(?:best[- ]?sell(?:er|ers|ing)|top[- ]rated|most popular|only \d+ left|selling fast|limited stock|almost gone|low stock)\b/i
      ];
      for (const re of patterns) {
        const m = words.match(re);
        if (m) fail(`${file}: "${m[0]}" is not in the data`);
      }
      const all = nodes(
        [...html.matchAll(/<script\b[^>]*application\/ld\+json[^>]*>([\s\S]*?)<\/script>/gi)].map((m) => {
          try {
            return JSON.parse(m[1]);
          } catch {
            return null;
          }
        })
      );
      for (const n of all) {
        if ('aggregateRating' in n || 'reviewRating' in n || 'ratingValue' in n) fail(`${file}: a rating in JSON-LD the data does not hold`);
        for (const r of [].concat(n.review ?? [])) {
          const body = clean(r?.reviewBody ?? r?.description ?? '');
          if (!quotes.some((q) => body && (q.includes(body) || body.includes(q)))) fail(`${file}: a review in JSON-LD the data does not hold`);
        }
      }
    }
  }
};

if (!checks[name]) fail(`unknown check: ${name}`);
checks[name]();
console.log(`ok: ${name}`);
