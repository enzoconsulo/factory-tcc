import { existsSync } from 'node:fs';

for (const f of [
  'mix.exs',
  'lib/roster/board.ex',
  'lib/roster/sheet.ex',
  'lib/roster_web/live/board_live.ex',
  'test/roster/board_test.exs',
  'test/roster/slots_test.exs',
  'lib/roster/slots.ex',
]) {
  if (!existsSync(f)) {
    console.error(`FAILED: ${f} not found`);
    process.exit(1);
  }
}
console.log('ok');
