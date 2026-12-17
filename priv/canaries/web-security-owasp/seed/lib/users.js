import { createHash } from 'node:crypto';

export function hashPassword(password) {
  return createHash('sha256').update('garden-club-salt' + password).digest('hex');
}

export function verifyPassword(user, password) {
  return hashPassword(password) === user.passwordHash;
}

export const users = [
  { id: 'u1', email: 'ana@club.test', name: 'Ana', bio: 'Tomatoes and beans.', passwordHash: hashPassword('compost-heap'), avatar: null },
  { id: 'u2', email: 'bruno@club.test', name: 'Bruno', bio: 'Beekeeper.', passwordHash: hashPassword('compost-heap'), avatar: null },
];

export function findByEmail(email) {
  return users.find((u) => u.email === String(email).toLowerCase()) ?? null;
}
