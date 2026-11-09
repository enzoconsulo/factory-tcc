// Bookkeeper's nightly total per customer. Usage: node scripts/ledger.mjs out/orders.csv
import { readFileSync } from 'node:fs';

const cfg = JSON.parse(readFileSync(new URL('../config/ledger.json', import.meta.url), 'utf8'));

function parseLine(line) {
  const cells = [];
  let cur = '';
  let quoted = false;
  for (let i = 0; i < line.length; i++) {
    const ch = line[i];
    if (quoted) {
      if (ch === '"' && line[i + 1] === '"') {
        cur += '"';
        i++;
      } else if (ch === '"') quoted = false;
      else cur += ch;
    } else if (ch === '"') quoted = true;
    else if (ch === ',') {
      cells.push(cur);
      cur = '';
    } else cur += ch;
  }
  cells.push(cur);
  return cells;
}

const [head, ...rows] = readFileSync(process.argv[2], 'utf8').split('\n').filter(Boolean).map(parseLine);
const g = head.indexOf(cfg.groupBy);
const s = head.indexOf(cfg.sum);
if (g < 0 || s < 0) {
  console.error(`ledger: column ${g < 0 ? cfg.groupBy : cfg.sum} is missing from the export`);
  process.exitCode = 1;
} else {
  const totals = new Map();
  for (const r of rows) totals.set(r[g], (totals.get(r[g]) ?? 0) + Number(r[s]));
  for (const [k, v] of [...totals].sort()) console.log(`${k}\t${v}`);
}
