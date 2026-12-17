import { existsSync, readFileSync } from 'node:fs';

if (!existsSync('index.html')) {
  console.error('FAILED: index.html not found');
  process.exit(1);
}
const html = readFileSync('index.html', 'utf8');
for (const id of ['account-button', 'account-menu', 'filters-button', 'filters-panel']) {
  if (!new RegExp(`id\\s*=\\s*["']${id}["']`).test(html)) {
    console.error(`FAILED: no element with id ${id}`);
    process.exit(1);
  }
}
console.log('ok: the menu, the panel and their buttons exist');
