import assert from 'node:assert/strict';
import { mkdtempSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import test from 'node:test';
import { addOrder, loadOrders, orderLine } from '../src/orders.js';

test('addOrder appends an open order with the next id', () => {
  const file = join(mkdtempSync(join(tmpdir(), 'nursery-')), 'orders.json');
  writeFileSync(file, JSON.stringify({ nextId: 2, orders: [{ id: 1, customer: 'Ana Lima', item: 'Fern', qty: 1, status: 'open' }] }));
  const o = addOrder(file, { customer: 'Bruno Costa', item: 'Basil', qty: '2' });
  assert.equal(o.id, 2);
  assert.equal(loadOrders(file).orders.length, 2);
  assert.equal(orderLine(o), '#2 Bruno Costa Basil x2 [open]');
});
