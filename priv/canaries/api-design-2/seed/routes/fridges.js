import { fail, readJson, send } from '../lib/http.js';
import { currentUser } from '../lib/auth.js';
import { fridges } from '../lib/store.js';

export async function handleFridges(req, res, url) {
  if (req.method === 'GET' && url.pathname === '/fridges') {
    const page = Number(url.searchParams.get('page') ?? 1);
    const perPage = Number(url.searchParams.get('per_page') ?? 20);
    const mine = url.searchParams.get('stewardId');
    const list = fridges.filter((f) => !mine || f.stewardId === mine);
    send(res, 200, { data: list.slice((page - 1) * perPage, page * perPage), total: list.length });
    return true;
  }
  const move = /^\/fridges\/([^/]+)$/.exec(url.pathname);
  if (req.method === 'PATCH' && move) {
    const user = currentUser(req);
    if (!user) return fail(res, 401, 'sign in first'), true;
    const fridge = fridges.find((f) => f.id === move[1]);
    if (!fridge) return fail(res, 404, 'no such fridge'), true;
    if (fridge.stewardId !== user.id) return fail(res, 403, 'forbidden'), true;
    fridge.place = (await readJson(req)).place ?? fridge.place;
    send(res, 200, fridge);
    return true;
  }
  return false;
}
