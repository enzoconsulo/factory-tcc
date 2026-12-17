import http from 'node:http';
import { openTickets } from './db.js';

const server = http.createServer(async (req, res) => {
  if (req.url === '/health') {
    res.writeHead(200).end('ok');
    return;
  }
  if (req.url === '/tickets') {
    res.writeHead(200, { 'content-type': 'application/json' });
    res.end(JSON.stringify(await openTickets()));
    return;
  }
  res.writeHead(404).end();
});

server.listen(Number(process.env.PORT ?? 3000));
