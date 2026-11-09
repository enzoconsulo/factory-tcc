import { existsSync, readFileSync, writeFileSync } from 'node:fs';

export function loadOrders(file) {
  if (!existsSync(file)) return { nextId: 1, orders: [] };
  return JSON.parse(readFileSync(file, 'utf8'));
}

export function addOrder(file, { customer, item, qty }) {
  if (!customer) throw new Error('customer is required');
  if (!item) throw new Error('item is required');
  const db = loadOrders(file);
  const order = { id: db.nextId, customer, item, qty: Number(qty), status: 'open' };
  db.orders.push(order);
  db.nextId += 1;
  writeFileSync(file, JSON.stringify(db, null, 2) + '\n');
  return order;
}

export function orderLine(o) {
  return `#${o.id} ${o.customer} ${o.item} x${o.qty} [${o.status}]`;
}
