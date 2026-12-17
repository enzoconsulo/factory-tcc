import { existsSync } from 'node:fs';

for (const f of ['report.py', 'requirements.txt', 'README.md', 'data/orders.csv', 'data/customers.csv']) {
  if (!existsSync(f)) {
    console.error(`FAILED: ${f} not found`);
    process.exit(1);
  }
}
console.log('ok');
