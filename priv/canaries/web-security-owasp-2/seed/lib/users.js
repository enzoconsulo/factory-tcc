import { createHash } from 'node:crypto';

export function hashPassword(password) {
  return createHash('sha1').update('potluck-salt' + password).digest('hex');
}

export function verifyPassword(user, password) {
  return hashPassword(password) === user.passwordHash;
}

export const users = [
  { id: 'n1', email: 'rosa@block.test', name: 'Rosa', passwordHash: hashPassword('long-table') },
  { id: 'n2', email: 'tomas@block.test', name: 'Tomas', passwordHash: hashPassword('long-table') },
];

export function findByEmail(email) {
  return users.find((u) => u.email === String(email).toLowerCase()) ?? null;
}
