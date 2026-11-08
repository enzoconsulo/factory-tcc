import { existsSync } from 'node:fs';

for (const f of ['gerar.py', 'data/manual.json', 'assets/selo.png']) {
  if (!existsSync(f)) {
    console.error(`FAILED: ${f} not found`);
    process.exit(1);
  }
}
console.log('ok');
