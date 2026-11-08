import { createServer } from 'node:http';
import { listPiecesPage } from './pieces.js';

createServer(async (req, res) => {
  const url = new URL(req.url, 'http://x');
  const rows = await listPiecesPage(Number(url.searchParams.get('member')), Number(url.searchParams.get('page') ?? 1));
  res.setHeader('content-type', 'application/json');
  res.end(JSON.stringify(rows));
}).listen(3000);
