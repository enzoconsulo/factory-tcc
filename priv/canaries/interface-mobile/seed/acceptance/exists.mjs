import { existsSync, readFileSync } from 'node:fs';

const files = ['package.json', 'app.json', 'src/theme.ts', 'src/api.ts', 'src/app/_layout.tsx', 'src/app/index.tsx', 'src/app/produce/index.tsx', 'src/app/produce/new.tsx'];
for (const f of files) {
  if (!existsSync(f)) {
    console.error(`FAILED: ${f} not found`);
    process.exit(1);
  }
}
for (const f of ['package.json', 'app.json']) JSON.parse(readFileSync(f, 'utf8'));
if (!readFileSync('src/app/index.tsx', 'utf8').includes('/produce')) {
  console.error('FAILED: the home screen no longer links to /produce');
  process.exit(1);
}
console.log('ok');
