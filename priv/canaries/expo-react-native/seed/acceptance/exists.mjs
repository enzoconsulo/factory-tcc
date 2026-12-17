import { existsSync } from 'node:fs';

const files = [
  'package.json',
  'src/theme.ts',
  'src/api.ts',
  'src/session.ts',
  'src/app/_layout.tsx',
  'src/app/index.tsx',
  'src/app/sign-in.tsx',
  'src/app/requests/index.tsx',
  'src/app/requests/[id].tsx',
  'src/app/requests/new.tsx',
];
for (const f of files) {
  if (!existsSync(f)) {
    console.error(`FAILED: ${f} not found`);
    process.exit(1);
  }
}
console.log('ok');
