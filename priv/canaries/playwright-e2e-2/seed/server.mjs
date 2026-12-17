import { createServer } from 'node:http';
import { readFileSync } from 'node:fs';

const page = readFileSync(new URL('./public/index.html', import.meta.url));

createServer((req, res) => {
  if (req.method === 'POST' && req.url === '/api/order') {
    let body = '';
    req.on('data', (d) => (body += d));
    req.on('end', () => {
      let zip = '';
      try {
        zip = JSON.parse(body).zip ?? '';
      } catch {}
      const ok = /^\d{5}$/.test(zip);
      // The payment gateway takes a moment to answer.
      setTimeout(() => {
        res.writeHead(ok ? 201 : 422, { 'content-type': 'application/json' });
        res.end(JSON.stringify(ok ? { ok: true } : { error: 'invalid zip' }));
      }, 400);
    });
    return;
  }
  res.writeHead(200, { 'content-type': 'text/html; charset=utf-8' });
  res.end(page);
}).listen(Number(process.env.PORT ?? 4180));
