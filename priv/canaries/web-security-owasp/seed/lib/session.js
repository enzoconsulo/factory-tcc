import { users } from './users.js';

const sessions = new Map();

export function create(userId) {
  const id = Math.random().toString(36).slice(2);
  sessions.set(id, userId);
  return id;
}

export function destroy(id) {
  sessions.delete(id);
}

export function cookieFor(id) {
  return `sid=${id}; Path=/; HttpOnly`;
}

export function fromRequest(req) {
  const id = /(?:^|;\s*)sid=([^;]+)/.exec(req.headers.cookie ?? '')?.[1];
  const userId = id && sessions.get(id);
  return userId ? { id, user: users.find((u) => u.id === userId) } : null;
}
