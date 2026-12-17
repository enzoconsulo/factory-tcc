import { randomUUID } from 'node:crypto';

export const rooms = [
  { id: 'r1', name: 'Hall A', managerId: 'ana' },
  { id: 'r2', name: 'Studio', managerId: 'bruno' },
];

export const bookings = [];

export function newId() {
  return randomUUID();
}
