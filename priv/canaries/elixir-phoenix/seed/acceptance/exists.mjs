import { existsSync } from 'node:fs';

for (const f of [
  'mix.exs',
  'lib/pantry/stock.ex',
  'lib/pantry/report.ex',
  'lib/pantry_web/live/stock_live.ex',
  'test/pantry/stock_test.exs',
  'test/pantry/expiry_test.exs',
  'lib/pantry/expiry.ex',
]) {
  if (!existsSync(f)) {
    console.error(`FAILED: ${f} not found`);
    process.exit(1);
  }
}
console.log('ok');
