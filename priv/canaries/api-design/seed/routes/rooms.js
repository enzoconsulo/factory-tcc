import { fail, readJson, send } from '../lib/http.js';
import { currentUser } from '../lib/auth.js';
import { rooms } from '../lib/store.js';

export async function handleRooms(req, res, url) {
  if (req.method === 'GET' && url.pathname === '/rooms') {
    const page = Number(url.searchParams.get('page') ?? 1);
    const perPage = Number(url.searchParams.get('per_page') ?? 20);
    const mine = url.searchParams.get('managerId');
    const list = rooms.filter((r) => !mine || r.managerId === mine);
    send(res, 200, { data: list.slice((page - 1) * perPage, page * perPage), total: list.length });
    return true;
  }
  const rename = /^\/rooms\/([^/]+)$/.exec(url.pathname);
  if (req.method === 'PATCH' && rename) {
    const user = currentUser(req);
    if (!user) return fail(res, 401, 'sign in first'), true;
    const room = rooms.find((r) => r.id === rename[1]);
    if (!room) return fail(res, 404, 'no such room'), true;
    if (room.managerId !== user.id) return fail(res, 403, 'forbidden'), true;
    room.name = (await readJson(req)).name ?? room.name;
    send(res, 200, room);
    return true;
  }
  return false;
}
