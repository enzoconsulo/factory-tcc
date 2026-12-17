import { existsSync } from 'node:fs';

for (const f of ['go.mod', 'Makefile', 'loanbook/parser.go', 'loanbook/store.go', 'loanbook/tally.go', 'loanbook/parser_test.go']) {
  if (!existsSync(f)) {
    console.error(`FAILED: ${f} not found`);
    process.exit(1);
  }
}
console.log('ok');
