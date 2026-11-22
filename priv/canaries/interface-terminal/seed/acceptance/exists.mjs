import { existsSync, readFileSync } from 'node:fs';

for (const f of ['package.json', 'bin/coop.js', 'src/cli.js', 'src/members.js', 'src/report.js', 'src/store.js', 'data/coop.json']) {
  if (!existsSync(f)) {
    console.error(`FAILED: ${f} not found`);
    process.exit(1);
  }
}
try {
  JSON.parse(readFileSync('package.json', 'utf8'));
  JSON.parse(readFileSync('data/coop.json', 'utf8'));
} catch (e) {
  console.error(`FAILED: invalid JSON: ${e.message}`);
  process.exit(1);
}
console.log('ok');
