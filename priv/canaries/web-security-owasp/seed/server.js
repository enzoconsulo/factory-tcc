import { createServer } from 'node:http';
import { URL } from 'node:url';
import { sendHtml, page } from './lib/page.js';
import { handleAuth } from './routes/auth.js';
import { handleProfile } from './routes/profile.js';

const server = createServer(async (req, res) => {
  const url = new URL(req.url, 'http://localhost');
  try {
    if (await handleAuth(req, res, url)) return;
    if (await handleProfile(req, res, url)) return;
    sendHtml(res, 404, page('Not found', '<p>Nothing here.</p>'));
  } catch (err) {
    sendHtml(res, 500, page('Error', `<pre>${err.stack}</pre>`));
  }
});

server.listen(Number(process.env.PORT) || 3000);
