import { createServer } from 'node:http';
import { URL } from 'node:url';
import { fail } from './lib/http.js';
import { handleFridges } from './routes/fridges.js';
import { handleRestocks } from './routes/restocks.js';

const server = createServer(async (req, res) => {
  const url = new URL(req.url, 'http://localhost');
  try {
    if (await handleFridges(req, res, url)) return;
    if (await handleRestocks(req, res, url)) return;
    fail(res, 404, 'not found');
  } catch (err) {
    fail(res, 500, err.message);
  }
});

server.listen(Number(process.env.PORT) || 3000);
