import { existsSync } from 'node:fs';

for (const f of ['Cargo.toml', 'Makefile', 'src/lib.rs', 'src/pack.rs', 'src/poll.rs', 'tests/pack.rs']) {
  if (!existsSync(f)) {
    console.error(`FAILED: ${f} not found`);
    process.exit(1);
  }
}
console.log('ok');
