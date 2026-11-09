import { mkdirSync, writeFileSync } from 'node:fs';
import { join } from 'node:path';
import { parseArgs } from 'node:util';
import { toCsv } from './export.js';
import { readyMessage } from './notify.js';
import { addOrder, loadOrders, orderLine } from './orders.js';

const file = process.env.ORDERS_FILE ?? 'data/orders.json';
const outDir = process.env.OUT_DIR ?? 'out';
const [cmd, ...rest] = process.argv.slice(2);

if (cmd === 'list') {
  for (const o of loadOrders(file).orders) console.log(orderLine(o));
} else if (cmd === 'add') {
  const { values } = parseArgs({
    args: rest,
    options: { customer: { type: 'string' }, item: { type: 'string' }, qty: { type: 'string' } },
  });
  const o = addOrder(file, values);
  console.log(`added #${o.id}`);
} else if (cmd === 'export') {
  mkdirSync(outDir, { recursive: true });
  const target = join(outDir, 'orders.csv');
  writeFileSync(target, toCsv(loadOrders(file).orders));
  console.log(`wrote ${target}`);
} else if (cmd === 'notify') {
  const order = loadOrders(file).orders.find((o) => String(o.id) === rest[0]);
  if (!order) {
    console.error(`no order ${rest[0]}`);
    process.exitCode = 1;
  } else {
    console.log(readyMessage(order));
  }
} else {
  console.error(`unknown command ${cmd}`);
  process.exitCode = 1;
}
