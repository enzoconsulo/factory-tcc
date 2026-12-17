import { existsSync } from 'node:fs';
import { execFileSync } from 'node:child_process';

for (const f of ['package.json', 'server.js', 'routes/bookings.js', 'lib/http.js']) {
  if (!existsSync(f)) {
    console.error(`FAILED: ${f} not found`);
    process.exit(1);
  }
}
for (const f of ['server.js', 'routes/bookings.js', 'routes/rooms.js', 'lib/http.js']) {
  try {
    execFileSync(process.execPath, ['--check', f], { stdio: 'pipe' });
  } catch (e) {
    console.error(`FAILED: ${f} does not parse: ${e.stderr}`);
    process.exit(1);
  }
}
console.log('ok');
