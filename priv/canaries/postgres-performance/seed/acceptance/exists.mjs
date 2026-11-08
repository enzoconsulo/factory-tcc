import { existsSync, readdirSync } from 'node:fs';
import { execFileSync } from 'node:child_process';

for (const f of ['package.json', 'migrations/001_init.sql', 'scripts/migrate.js', 'src/studio.js', 'src/pieces.js', 'src/notify.js']) {
  if (!existsSync(f)) {
    console.error(`FAILED: ${f} not found`);
    process.exit(1);
  }
}
if (readdirSync('migrations').filter((f) => f.endsWith('.sql')).length < 2) {
  console.error('FAILED: no new migration beside 001_init.sql');
  process.exit(1);
}
for (const f of ['scripts/migrate.js', 'src/studio.js', 'src/pieces.js', 'src/notify.js']) {
  try {
    execFileSync(process.execPath, ['--check', f], { stdio: 'pipe' });
  } catch (e) {
    console.error(`FAILED: ${f} does not parse: ${e.stderr}`);
    process.exit(1);
  }
}
console.log('ok');
