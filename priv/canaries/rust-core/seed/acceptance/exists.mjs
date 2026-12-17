import { existsSync } from 'node:fs';

for (const f of ['Cargo.toml', 'Makefile', 'src/lib.rs', 'src/split.rs', 'src/retry.rs', 'tests/split.rs']) {
  if (!existsSync(f)) {
    console.error(`FAILED: ${f} not found`);
    process.exit(1);
  }
}
console.log('ok');
