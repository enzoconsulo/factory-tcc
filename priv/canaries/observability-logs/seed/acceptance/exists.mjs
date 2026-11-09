import { existsSync } from 'node:fs';
import { execFileSync } from 'node:child_process';

for (const f of ['package.json', 'src/server.js', 'src/routes.js', 'src/payments.js', 'src/metrics.js', 'src/log.js']) {
  if (!existsSync(f)) {
    console.error(`FAILED: ${f} not found`);
    process.exit(1);
  }
}
for (const f of ['src/server.js', 'src/routes.js', 'src/payments.js', 'src/metrics.js', 'src/log.js', 'src/store.js']) {
  try {
    execFileSync(process.execPath, ['--check', f], { stdio: 'pipe' });
  } catch (e) {
    console.error(`FAILED: ${f} does not parse: ${e.stderr}`);
    process.exit(1);
  }
}
console.log('ok');
