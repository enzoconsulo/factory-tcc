import { createServer } from 'node:http';
import { URL } from 'node:url';
import { PORT } from './lib/config.js';
import { sendHtml, page } from './lib/page.js';
import { handleAuth } from './routes/auth.js';
import { handleDishes } from './routes/dishes.js';
import { handleNeighbours } from './routes/neighbours.js';

const server = createServer(async (req, res) => {
  const url = new URL(req.url, 'http://localhost');
  try {
    if (await handleNeighbours(req, res, url)) return;
    if (await handleAuth(req, res, url)) return;
    if (await handleDishes(req, res, url)) return;
    sendHtml(res, 404, page('Not found', '<p>Nothing here.</p>'));
  } catch (err) {
    console.error(err);
    sendHtml(res, 500, page('Error', '<p>Something went wrong.</p>'));
  }
});

server.listen(PORT);
