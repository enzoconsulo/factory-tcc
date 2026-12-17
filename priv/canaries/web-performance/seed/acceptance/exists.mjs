import { existsSync } from 'node:fs';
import { execFileSync } from 'node:child_process';

for (const f of ['package.json', 'server.js', 'public/index.html', 'public/schedule.html', 'public/fares.html']) {
  if (!existsSync(f)) {
    console.error(`FAILED: ${f} not found`);
    process.exit(1);
  }
}
for (const f of ['server.js', 'public/assets/app.3f9a1c.js', 'public/assets/lazy.4d8e02.js']) {
  try {
    execFileSync(process.execPath, ['--check', f], { stdio: 'pipe' });
  } catch (e) {
    console.error(`FAILED: ${f} does not parse: ${e.stderr}`);
    process.exit(1);
  }
}
console.log('ok');
