import { createServer } from 'node:http';
import { listReceiptsPage } from './receipts.js';

createServer(async (req, res) => {
  const url = new URL(req.url, 'http://x');
  const rows = await listReceiptsPage(Number(url.searchParams.get('stall')), Number(url.searchParams.get('page') ?? 1));
  res.setHeader('content-type', 'application/json');
  res.end(JSON.stringify(rows));
}).listen(3000);
