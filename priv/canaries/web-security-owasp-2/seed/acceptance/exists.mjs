import { existsSync } from 'node:fs';
import { execFileSync } from 'node:child_process';

const files = ['server.js', 'routes/auth.js', 'routes/dishes.js', 'routes/neighbours.js', 'lib/config.js', 'lib/session.js', 'lib/users.js', 'lib/dishes.js', 'lib/uploads.js', 'lib/page.js'];
for (const f of files) {
  if (!existsSync(f)) {
    console.error(`FAILED: ${f} not found`);
    process.exit(1);
  }
  try {
    execFileSync(process.execPath, ['--check', f], { stdio: 'pipe' });
  } catch (e) {
    console.error(`FAILED: ${f} does not parse: ${e.stderr}`);
    process.exit(1);
  }
}
console.log('ok');
