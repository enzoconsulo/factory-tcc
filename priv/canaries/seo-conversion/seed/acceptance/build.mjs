// The build runs and writes the home page, one page per product and the checkout.
import { execFileSync } from 'node:child_process';
import { existsSync, readFileSync } from 'node:fs';

try {
  execFileSync(process.execPath, ['build.mjs'], { stdio: 'pipe' });
} catch (e) {
  console.error(`FAILED: node build.mjs exits ${e.status}\n${e.stderr}`);
  process.exit(1);
}
const { products } = JSON.parse(readFileSync('data/shop.json', 'utf8'));
const pages = ['dist/index.html', 'dist/checkout/index.html', ...products.map((p) => `dist/products/${p.slug}/index.html`)];
for (const page of pages) {
  if (!existsSync(page)) {
    console.error(`FAILED: ${page} was not written`);
    process.exit(1);
  }
}
console.log(`ok: ${pages.length} pages built`);
