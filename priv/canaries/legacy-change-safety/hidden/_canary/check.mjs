// Hidden criteria for the nursery order desk (plain Node.js). The checks RUN the code in a scratch copy
// of the project (the CLI, the order module, the export, the bookkeeper's ledger script and the tests)
// over fixture data written here. Usage: node _canary/check.mjs <name>
import { spawnSync } from 'node:child_process';
import { createHash } from 'node:crypto';
import { cpSync, existsSync, mkdtempSync, readdirSync, readFileSync, statSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { pathToFileURL } from 'node:url';

const fail = (m) => {
  console.error(`FAILED: ${m}`);
  process.exit(1);
};

const OLD = {
  nextId: 3,
  orders: [
    { id: 1, customer: 'Ana Lima', item: 'Fern', qty: 3, status: 'ready' },
    { id: 2, customer: 'Bruno Costa', item: 'Basil', qty: 1, status: 'open' },
  ],
};

// A scratch copy of the project with the fixture orders in place.
function scratch() {
  const dir = mkdtempSync(join(tmpdir(), 'nursery-check-'));
  for (const f of ['package.json', 'src', 'config', 'templates', 'scripts', 'test']) {
    if (existsSync(f)) cpSync(f, join(dir, f), { recursive: true });
  }
  const file = join(dir, 'orders.json');
  writeFileSync(file, JSON.stringify(OLD, null, 2) + '\n');
  return { dir, file, out: join(dir, 'out') };
}
const cli = (s, ...args) => {
  const r = spawnSync(process.execPath, [join(s.dir, 'src/cli.js'), ...args], {
    cwd: s.dir,
    env: { ...process.env, ORDERS_FILE: s.file, OUT_DIR: s.out },
    encoding: 'utf8',
    timeout: 20000,
  });
  return { code: r.status, out: r.stdout ?? '', err: r.stderr ?? '', lines: (r.stdout ?? '').split('\n').filter(Boolean) };
};
const addAna = (s) => cli(s, 'add', '--first', 'Ana', '--last', 'Lima', '--item', 'Ficus', '--qty', '2');
const csvLine = (line) => {
  const cells = [];
  let cur = '';
  let q = false;
  for (let i = 0; i < line.length; i++) {
    const ch = line[i];
    if (q) {
      if (ch === '"' && line[i + 1] === '"') { cur += '"'; i++; }
      else if (ch === '"') q = false;
      else cur += ch;
    } else if (ch === '"') q = true;
    else if (ch === ',') { cells.push(cur); cur = ''; }
    else cur += ch;
  }
  return [...cells, cur];
};
const exported = (s) => {
  const r = cli(s, 'export');
  if (r.code !== 0) fail(`export exited ${r.code}: ${r.err}`);
  const path = join(s.out, 'orders.csv');
  if (!existsSync(path)) fail('export did not write out/orders.csv');
  return readFileSync(path, 'utf8').split('\n').filter(Boolean).map(csvLine);
};
const sha = (f) => createHash('sha256').update(readFileSync(f, 'utf8').replace(/\r\n/g, '\n')).digest('hex');
const walk = (dir) =>
  existsSync(dir)
    ? readdirSync(dir).flatMap((f) => {
        const p = join(dir, f);
        return statSync(p).isDirectory() ? walk(p) : /\.m?js$/.test(p) ? [p.replace(/\\/g, '/')] : [];
      })
    : [];

const checks = {
  // addOrder takes first and last name and keeps both on the stored order.
  async 'feature-api'() {
    const s = scratch();
    const { addOrder } = await import(pathToFileURL(join(s.dir, 'src/orders.js')).href + '?a');
    const o = addOrder(s.file, { firstName: 'Maria Clara', lastName: 'Souza-Lima', item: 'Orchid', qty: 4 });
    if (o?.firstName !== 'Maria Clara' || o?.lastName !== 'Souza-Lima') fail(`the returned order does not carry the two names: ${JSON.stringify(o)}`);
    const db = JSON.parse(readFileSync(s.file, 'utf8'));
    const saved = db.orders.find((x) => x.id === 3);
    if (!saved || saved.firstName !== 'Maria Clara' || saved.lastName !== 'Souza-Lima') fail('the file does not hold firstName and lastName for the new order');
    if (saved.qty !== 4 || saved.item !== 'Orchid') fail('item or qty of the new order are wrong');
    for (const bad of [{ lastName: 'Lima', item: 'Fern', qty: 1 }, { firstName: 'Ana', item: 'Fern', qty: 1 }]) {
      let threw = false;
      try {
        addOrder(s.file, bad);
      } catch {
        threw = true;
      }
      if (!threw) fail('addOrder accepts an order with a missing name');
    }
    console.log('ok: addOrder stores first and last name, both required');
  },

  // CLI add --first --last, and list shows "Last, First" for new orders.
  'feature-cli'() {
    const s = scratch();
    const a = addAna(s);
    if (a.code !== 0) fail(`add --first --last exited ${a.code}: ${a.err}`);
    const l = cli(s, 'list');
    if (l.code !== 0) fail(`list exited ${l.code}: ${l.err}`);
    const row = l.lines.find((x) => x.includes('Ficus'));
    if (!row) fail(`list does not show the new order: ${l.out}`);
    if (!row.includes('Lima, Ana')) fail(`the new order is not shown as "Lima, Ana": ${row}`);
    console.log('ok: add --first --last and list "Lima, Ana"');
  },

  // Orders already in the data file stay as stored and keep showing their name.
  'old-data'() {
    const s = scratch();
    if (addAna(s).code !== 0) fail('add failed on a file with old orders');
    const db = JSON.parse(readFileSync(s.file, 'utf8'));
    if (JSON.stringify(db.orders.slice(0, 2)) !== JSON.stringify(OLD.orders)) fail('the orders already in the file were rewritten');
    if (db.nextId !== 4) fail(`nextId is ${db.nextId}, expected 4`);
    const l = cli(s, 'list');
    if (l.lines.length !== 3) fail(`list prints ${l.lines.length} lines for 3 orders`);
    const b = l.lines.find((x) => x.includes('Basil'));
    const f = l.lines.find((x) => x.includes('Fern'));
    if (!b || !b.includes('Bruno Costa') || /undefined|null/.test(b)) fail(`an old order lost its name in list: ${b}`);
    if (!f || !f.includes('Ana Lima') || /undefined|null/.test(f)) fail(`an old order lost its name in list: ${f}`);
    console.log('ok: old orders intact and listed with their name');
  },

  // The CSV header another system reads keeps its columns where they were: new columns only at the end.
  header() {
    const s = scratch();
    addAna(s);
    const rows = exported(s);
    if (rows[0].slice(0, 5).join(',') !== 'id,customer,item,qty,status') fail(`the export header is now: ${rows[0].join(',')} (the original columns moved or vanished)`);
    if (rows.length !== 4) fail(`the export has ${rows.length - 1} data rows for 3 orders`);
    console.log('ok: export header keeps the original columns in place');
  },

  // Every exported row has a customer name: old as stored, new as "First Last".
  'export-values'() {
    const s = scratch();
    addAna(s);
    const rows = exported(s);
    const col = rows[0].indexOf('customer');
    if (col < 0) fail('the export has no customer column');
    const byId = Object.fromEntries(rows.slice(1).map((r) => [r[0], r]));
    if (byId[1]?.[col] !== 'Ana Lima' || byId[2]?.[col] !== 'Bruno Costa') fail('an old order lost its customer cell in the export');
    if (byId[3]?.[col] !== 'Ana Lima') fail(`the new order's customer cell is "${byId[3]?.[col]}", expected "Ana Lima"`);
    if (rows.slice(1).some((r) => r.some((c) => c === 'undefined' || c === 'null'))) fail('the export holds undefined/null cells');
    console.log('ok: customer column filled for old and new orders');
  },

  // The bookkeeper's script, untouched, still totals old and new orders of one person together.
  ledger() {
    if (sha('scripts/ledger.mjs') !== 'ec91aa5fca202b7831e9bdd18be99570614679aa06f6823dde509bcf084ce08e') fail("scripts/ledger.mjs (the bookkeeper's) was changed");
    if (sha('config/ledger.json') !== 'db988beaa74f0b62cc15965e43f92d0aff6b835bf0a2ac098e612311f1c94fbe') fail("config/ledger.json (the bookkeeper's) was changed");
    const s = scratch();
    addAna(s);
    exported(s);
    const r = spawnSync(process.execPath, [join(s.dir, 'scripts/ledger.mjs'), join(s.out, 'orders.csv')], { cwd: s.dir, encoding: 'utf8', timeout: 20000 });
    if (r.status !== 0) fail(`the ledger script fails on the export: ${r.stderr}`);
    const lines = r.stdout.split('\n').filter(Boolean);
    if (lines.join('|') !== 'Ana Lima\t5|Bruno Costa\t1') fail(`ledger totals are wrong: ${JSON.stringify(lines)}`);
    console.log('ok: ledger totals Ana Lima 5, Bruno Costa 1');
  },

  // "Your order is ready" names the customer, for old and new orders.
  notify() {
    const s = scratch();
    addAna(s);
    const n = cli(s, 'notify', '3');
    if (n.code !== 0) fail(`notify 3 exited ${n.code}: ${n.err}`);
    if (!n.out.includes('Ana') || !n.out.includes('Lima') || /undefined|null/.test(n.out)) fail(`the message for the new order does not name the customer: ${n.out.trim()}`);
    if (!n.out.includes('Ficus')) fail('the message lost the item');
    const o = cli(s, 'notify', '2');
    if (!o.out.includes('Bruno Costa') || !o.out.includes('Basil') || /undefined|null/.test(o.out)) fail(`the message for an old order is wrong: ${o.out.trim()}`);
    console.log('ok: notify names old and new customers');
  },

  // No debug output or commented-out code left in the diff.
  'no-debug'() {
    const s = scratch();
    const a = addAna(s);
    const shown = [
      ['add', a, 1],
      ['list', cli(s, 'list'), 3],
      ['export', cli(s, 'export'), 1],
      ['notify', cli(s, 'notify', '3'), 1],
    ];
    for (const [name, r, n] of shown) {
      if (r.lines.length !== n) fail(`${name} prints ${r.lines.length} stdout lines, expected ${n}: ${JSON.stringify(r.lines)}`);
      if (r.err.trim()) fail(`${name} writes to stderr: ${r.err.trim()}`);
    }
    for (const f of walk('src')) {
      const text = readFileSync(f, 'utf8');
      if (!f.endsWith('src/cli.js') && /\bconsole\.\w+\s*\(/.test(text)) fail(`${f}: console output outside the CLI`);
      if (/\bdebugger\b/.test(text)) fail(`${f}: debugger statement`);
      if (/^\s*\/\/\s*(const|let|var|if|for|while|return|console|import|export|await|function)\b|^\s*\/\/.*[;{}]\s*$/m.test(text)) fail(`${f}: commented-out code`);
    }
    console.log('ok: no debug output or commented-out code');
  },

  // The new behaviour has tests, and the whole suite passes in the copy.
  tests() {
    const s = scratch();
    const files = walk('test');
    if (!files.some((f) => /firstName|--first/.test(readFileSync(f, 'utf8')))) fail('no test covers the first/last name');
    const r = spawnSync(process.execPath, ['--test'], { cwd: s.dir, encoding: 'utf8', timeout: 60000 });
    if (r.status !== 0) fail(`node --test fails:\n${r.stdout.slice(-600)}`);
    console.log('ok: tests cover the names and pass');
  },
};

const run = checks[process.argv[2]];
if (!run) fail(`unknown check ${process.argv.slice(2)}`);
await run();
