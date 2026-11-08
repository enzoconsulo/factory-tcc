import { randomUUID } from 'node:crypto';

export const fridges = [
  { id: 'f1', place: 'Market Street', stewardId: 'dora' },
  { id: 'f2', place: 'Library Yard', stewardId: 'edu' },
];

export const restocks = [];

export function newId() {
  return randomUUID();
}
