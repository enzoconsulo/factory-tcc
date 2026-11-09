// The new queries of the till. To build (see the README).
import { pool } from './db.js';

export async function listStallReceipts(stallId, cursor) {
  throw new Error('todo');
}

export async function receiptsSince(stallId, status, since) {
  throw new Error('todo');
}

export async function addLines(receiptId, lines) {
  throw new Error('todo');
}
