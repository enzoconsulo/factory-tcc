import { createServer } from 'node:http';
import { routes } from './routes.js';
import { countRequest } from './metrics.js';

export const server = createServer(async (req, res) => {
  const started = Date.now();
  const url = new URL(req.url, 'http://localhost');
  let status = 404;
  try {
    for (const route of routes) {
      const match = route.method === req.method && route.pattern.exec(url.pathname);
      if (!match) continue;
      const out = await route.handler(req, match.slice(1));
      status = out.status;
      if (out.text !== undefined) {
        res.writeHead(status, { 'content-type': 'text/plain' }).end(out.text);
      } else {
        res.writeHead(status, { 'content-type': 'application/json' }).end(JSON.stringify(out.body));
      }
      break;
    }
    if (status === 404 && !res.headersSent) res.writeHead(404).end();
  } catch (err) {
    console.error(err);
    status = 500;
    if (!res.headersSent) res.writeHead(500).end();
  }
  console.log(req.method + ' ' + req.url + ' ' + status + ' ' + (Date.now() - started) + 'ms');
  countRequest(req.method, req.url, Date.now() - started);
});

server.listen(process.env.PORT ?? 3000);
