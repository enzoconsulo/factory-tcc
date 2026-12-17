// Visible check: the deliverable files exist and are syntactically valid.
import { existsSync, readFileSync, writeFileSync, mkdtempSync } from 'node:fs';
import { spawnSync } from 'node:child_process';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const files = ['playwright.config.js', 'tests/search.spec.js', 'tests/cart.spec.js', 'tests/checkout.spec.js', 'tests/shipping.spec.js', 'tests/a11y.spec.js'];
const dir = mkdtempSync(join(tmpdir(), 'pw-check-'));
let bad = 0;
for (const f of files) {
  if (!existsSync(f)) {
    console.error(`missing: ${f}`);
    bad++;
    continue;
  }
  const copy = join(dir, f.replace(/[\\/]/g, '_') + '.mjs');
  writeFileSync(copy, readFileSync(f, 'utf8'));
  const r = spawnSync(process.execPath, ['--check', copy], { encoding: 'utf8' });
  if (r.status !== 0) {
    console.error(`syntax error in ${f}\n${r.stderr}`);
    bad++;
  }
}
process.exit(bad ? 1 : 0);
