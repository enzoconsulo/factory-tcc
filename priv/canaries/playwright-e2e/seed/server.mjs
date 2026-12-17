import { createServer } from 'node:http';
import { readFileSync } from 'node:fs';

const page = readFileSync(new URL('./public/index.html', import.meta.url));

createServer((req, res) => {
  if (req.method === 'POST' && req.url === '/api/subscribe') {
    let body = '';
    req.on('data', (d) => (body += d));
    req.on('end', () => {
      let email = '';
      try {
        email = JSON.parse(body).email ?? '';
      } catch {}
      const ok = /^[^@\s]+@[^@\s]+\.[^@\s]+$/.test(email);
      // The real mailer takes a moment to answer.
      setTimeout(() => {
        res.writeHead(ok ? 201 : 400, { 'content-type': 'application/json' });
        res.end(JSON.stringify(ok ? { ok: true } : { error: 'invalid email' }));
      }, 300);
    });
    return;
  }
  res.writeHead(200, { 'content-type': 'text/html; charset=utf-8' });
  res.end(page);
}).listen(Number(process.env.PORT ?? 4173));
