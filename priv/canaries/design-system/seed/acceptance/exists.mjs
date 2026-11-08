import { existsSync, readFileSync } from 'node:fs';
import { execFileSync } from 'node:child_process';

for (const f of ['index.html', 'tokens.css', 'components.css', 'app.js']) {
  if (!existsSync(f)) {
    console.error(`FAILED: ${f} not found`);
    process.exit(1);
  }
}
const html = readFileSync('index.html', 'utf8');
if (!/<link[^>]*stylesheet/i.test(html) || !/<script[^>]*app\.js/i.test(html)) {
  console.error('FAILED: index.html must link the stylesheets and app.js');
  process.exit(1);
}
try {
  execFileSync(process.execPath, ['--check', 'app.js'], { stdio: 'pipe' });
} catch (e) {
  console.error(`FAILED: app.js does not parse: ${e.stderr}`);
  process.exit(1);
}
console.log('ok');
