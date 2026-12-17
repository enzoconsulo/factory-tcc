import { existsSync, readFileSync } from 'node:fs';

if (!existsSync('index.html')) {
  console.error('FAILED: index.html not found');
  process.exit(1);
}
const html = readFileSync('index.html', 'utf8');
if (!/<table\b/i.test(html) || !/<button\b/i.test(html) || !/<input\b/i.test(html)) {
  console.error('FAILED: need a <table>, a <button> and an <input>');
  process.exit(1);
}
console.log('ok');
