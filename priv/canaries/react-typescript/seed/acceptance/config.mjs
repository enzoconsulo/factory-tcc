import { readFileSync } from 'node:fs';

const pkg = JSON.parse(readFileSync('package.json', 'utf8'));
const ts = JSON.parse(readFileSync('tsconfig.json', 'utf8'));
if (!pkg.dependencies?.react || ts.compilerOptions?.strict !== true) {
  console.error('FAILED: package.json must depend on react and tsconfig.json must stay strict');
  process.exit(1);
}
console.log('ok');
