// Builds the static shop into dist/ from data/shop.json. Usage: node build.mjs
import { mkdirSync, readFileSync, writeFileSync, copyFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { homePage, productPage, checkoutPage, shippingPage } from './src/render.mjs';

const data = JSON.parse(readFileSync('data/shop.json', 'utf8'));

const write = (path, text) => {
  const file = join('dist', path);
  mkdirSync(dirname(file), { recursive: true });
  writeFileSync(file, text);
};

write('index.html', homePage(data));
for (const product of data.products) {
  write(`products/${product.slug}/index.html`, productPage(data, product));
}
write('checkout/index.html', checkoutPage(data));
write('shipping/index.html', shippingPage(data));
copyFileSync('src/styles.css', join('dist', 'styles.css'));

const urls = ['/', ...data.products.map((p) => `/products/${p.slug}/`), '/checkout/', '/shipping/'];
write(
  'sitemap.xml',
  `<?xml version="1.0" encoding="UTF-8"?>
<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">
${urls.map((u) => `  <url><loc>${u}</loc></url>`).join('\n')}
</urlset>
`
);
write('robots.txt', 'User-agent: *\nAllow: /\nSitemap: /sitemap.xml\n');

console.log(`built ${data.products.length + 3} pages into dist/`);
