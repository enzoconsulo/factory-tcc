import { existsSync } from 'node:fs';

for (const f of ['gerar.py', 'README.md', 'data/review.json', 'data/route-map.png']) {
  if (!existsSync(f)) {
    console.error(`FAILED: ${f} not found`);
    process.exit(1);
  }
}
console.log('ok');
