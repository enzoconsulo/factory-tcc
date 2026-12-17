// The neighbour directory. Done and in use: not what is being built now.
import { fromRequest } from '../lib/session.js';
import { users } from '../lib/users.js';
import { page, sendHtml } from '../lib/page.js';

const greetings = new Map();

export async function handleNeighbours(req, res, url) {
  if (req.method === 'GET' && url.pathname === '/neighbours') {
    const rows = users.map((u) => `<li>${u.name}: ${greetings.get(u.id) ?? 'no greeting yet'}</li>`).join('');
    sendHtml(res, 200, page('Neighbours', `<ul>${rows}</ul>`));
    return true;
  }
  const m = /^\/neighbours\/([\w-]+)\/greeting$/.exec(url.pathname);
  if (req.method === 'POST' && m) {
    const session = fromRequest(req);
    if (!session) {
      sendHtml(res, 401, page('Sign in', '<p>Sign in first.</p>'));
      return true;
    }
    if (session.user.id !== m[1]) {
      sendHtml(res, 403, page('Forbidden', '<p>That is not your greeting.</p>'));
      return true;
    }
    greetings.set(m[1], 'hello');
    sendHtml(res, 200, page('Greeting', '<p>Saved.</p>'));
    return true;
  }
  return false;
}
