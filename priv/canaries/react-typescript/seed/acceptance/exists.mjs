import { existsSync, readFileSync } from 'node:fs';

for (const f of ['package.json', 'tsconfig.json', 'src/ActivityFeed.tsx']) {
  if (!existsSync(f)) {
    console.error(`FAILED: ${f} not found`);
    process.exit(1);
  }
}
JSON.parse(readFileSync('package.json', 'utf8'));
if (!/export\s+(function|const)\s+ActivityFeed\b/.test(readFileSync('src/ActivityFeed.tsx', 'utf8'))) {
  console.error('FAILED: src/ActivityFeed.tsx must export ActivityFeed');
  process.exit(1);
}
console.log('ok');
