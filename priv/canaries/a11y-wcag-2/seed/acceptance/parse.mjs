import { existsSync, readFileSync } from 'node:fs';
import { Script } from 'node:vm';

if (!existsSync('index.html')) {
  console.error('FAILED: index.html not found');
  process.exit(1);
}
const html = readFileSync('index.html', 'utf8');
const sources = [];
for (const m of html.matchAll(/<script\b([^>]*)>([\s\S]*?)<\/script>/gi)) {
  const src = /\bsrc\s*=\s*["']([^"']+)["']/i.exec(m[1]);
  if (src && !/^(https?:)?\/\//.test(src[1])) {
    if (existsSync(src[1])) sources.push([src[1], readFileSync(src[1], 'utf8')]);
  } else if (!src && m[2].trim()) sources.push(['inline', m[2]]);
}
for (const [name, code] of sources) {
  try {
    new Script(code, { filename: name });
  } catch (e) {
    console.error(`FAILED: ${name}: ${e.message}`);
    process.exit(1);
  }
}
console.log(`ok: ${sources.length} script(s) parse`);
