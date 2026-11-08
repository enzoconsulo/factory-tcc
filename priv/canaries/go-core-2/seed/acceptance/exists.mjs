import { existsSync } from 'node:fs';

for (const f of ['go.mod', 'Makefile', 'roster/parser.go', 'roster/store.go', 'roster/headcount.go', 'roster/parser_test.go']) {
  if (!existsSync(f)) {
    console.error(`FAILED: ${f} not found`);
    process.exit(1);
  }
}
console.log('ok');
