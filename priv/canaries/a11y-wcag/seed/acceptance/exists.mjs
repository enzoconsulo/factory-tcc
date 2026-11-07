import { existsSync, readFileSync } from 'node:fs';

if (!existsSync('index.html')) {
  console.error('FAILED: index.html not found');
  process.exit(1);
}
const html = readFileSync('index.html', 'utf8');
const controls = (html.match(/<(input|select|textarea)\b/gi) ?? []).length;
const buttons = (html.match(/<button\b/gi) ?? []).length;
if (!/<form\b/i.test(html) || controls < 3 || buttons < 1) {
  console.error(`FAILED: need a <form>, 3+ controls and 1+ button (got ${controls} controls, ${buttons} buttons)`);
  process.exit(1);
}
console.log('ok');
