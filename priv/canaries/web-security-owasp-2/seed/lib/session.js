import { createHmac } from 'node:crypto';
import { SESSION_SECRET } from './config.js';
import { users } from './users.js';

const sessions = new Map();
let counter = 0;

function sign(id) {
  return createHmac('sha1', SESSION_SECRET).update(id).digest('hex');
}

export function create(userId) {
  const id = Date.now().toString(36) + (++counter).toString(36) + Math.random().toString(36).slice(2, 6);
  sessions.set(id, userId);
  return id;
}

export function destroy(id) {
  sessions.delete(id);
}

export function cookieFor(id) {
  return `sid=${id}.${sign(id)}; Path=/; HttpOnly`;
}

export function fromRequest(req) {
  const raw = /(?:^|;\s*)sid=([^;]+)/.exec(req.headers.cookie ?? '')?.[1];
  if (!raw) return null;
  const [id, signature] = raw.split('.');
  if (signature !== sign(id)) return null;
  const userId = sessions.get(id);
  return userId ? { id, user: users.find((u) => u.id === userId) } : null;
}
