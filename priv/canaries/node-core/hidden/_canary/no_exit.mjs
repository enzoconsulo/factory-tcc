// Hidden: no `process.exit(` in src/. It cuts stdout/stderr still in the pipe buffer; the
// right way is `process.exitCode = N`. Comments are ignored.
import { readFileSync } from 'node:fs';
import { fail, jsFiles } from './util.mjs';

const files = jsFiles('src');
if (files.length === 0) fail('no source in src/');

const hits = files.flatMap((file) =>
  readFileSync(file, 'utf8')
    .replace(/\/\*[\s\S]*?\*\//g, (m) => m.replace(/[^\n]/g, ' '))
    .split('\n')
    .map((line, i) => [file, i + 1, line.replace(/\/\/.*$/, '')])
    .filter(([, , line]) => /\bprocess\.exit\s*\(/.test(line))
    .map(([f, n]) => `${f}:${n}`),
);

if (hits.length > 0) fail(`process.exit( in ${hits.join(', ')}`);
console.log(`ok: no process.exit( in ${files.length} source(s)`);
