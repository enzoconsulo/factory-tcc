import { readFileSync } from 'node:fs';

const cfg = JSON.parse(readFileSync(new URL('../config/export.json', import.meta.url), 'utf8'));

const cell = (v) => {
  const s = String(v ?? '');
  return /[",\n]/.test(s) ? `"${s.replace(/"/g, '""')}"` : s;
};

export function toCsv(orders) {
  const rows = orders.map((o) => cfg.columns.map((c) => cell(o[c])).join(','));
  return [cfg.columns.join(','), ...rows].join('\n') + '\n';
}
