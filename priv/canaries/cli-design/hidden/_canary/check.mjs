// Hidden criteria for the nursery stock desk (plain Node.js CLI). The checks RUN `node bin/nursery.js` against a
// temporary stock file (NURSERY_DATA), so the model's own data/plants.json is never touched, and look at the exit
// code and at which stream received what. Offline, nothing is installed. Usage: node _canary/check.mjs <name>
import { spawnSync } from 'node:child_process';
import { existsSync, mkdtempSync, readFileSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const fail = (m) => {
  console.error(`FAILED: ${m}`);
  process.exit(1);
};

const FIXTURE = [
  { id: 1, name: 'Basil', qty: 2 },
  { id: 2, name: 'Lavender', qty: 12 },
  { id: 3, name: 'Fern', qty: 4 },
  { id: 4, name: 'Rosemary', qty: 0 },
  { id: 5, name: 'Mint', qty: 9 },
];
const NAMES = FIXTURE.map((p) => p.name);

if (!existsSync('bin/nursery.js')) fail('bin/nursery.js not found');

// One run on a fresh stock file: { status, out, err, data() }.
const nursery = (args) => {
  const file = join(mkdtempSync(join(tmpdir(), 'nursery-')), 'plants.json');
  writeFileSync(file, JSON.stringify(FIXTURE, null, 2));
  const r = spawnSync(process.execPath, ['bin/nursery.js', ...args], {
    env: { ...process.env, NURSERY_DATA: file, NO_COLOR: '1' },
    encoding: 'utf8',
    timeout: 15000,
    input: '',
  });
  if (r.error) fail(`could not run \`nursery ${args.join(' ')}\`: ${r.error.message}`);
  return { status: r.status, out: r.stdout, err: r.stderr, data: () => JSON.parse(readFileSync(file, 'utf8')) };
};
const same = (a, b) => JSON.stringify(a) === JSON.stringify(b);
const show = (args, r) => `\`nursery ${args.join(' ')}\` -> exit ${r.status}, stdout ${JSON.stringify(r.out.slice(0, 120))}, stderr ${JSON.stringify(r.err.slice(0, 120))}`;
const lines = (s) => s.split(/\r?\n/).filter((l) => l.trim() !== '');
const idsOf = (arr) => arr.map((p) => p.id).sort((a, b) => a - b);

const UNKNOWN_ARGS = ['plant', 'restock', '99', '--qty', '3'];
const USAGE_CASES = [
  ['plant', 'restock', '1'],
  ['plant', 'restock', '1', '--qty', 'abc'],
  ['plant', 'restock', '1', '--qty', '0'],
  ['plant', 'restock', '1', '--qty', '-2'],
  ['plant', 'restock', '1', '--qty', '1.5'],
  ['plant', 'restock', '--qty', '3'],
];

const checks = {
  'restock-works'() {
    for (const [id, name, add, total] of [[1, 'Basil', 3, 5], [3, 'Fern', 10, 14]]) {
      const args = ['plant', 'restock', String(id), '--qty', String(add)];
      const r = nursery(args);
      if (r.status !== 0) fail(`restock must succeed: ${show(args, r)}`);
      const line = lines(r.out).find((l) => l.includes(name) && new RegExp(`(^|\\D)${id}(\\D|$)`).test(l) && new RegExp(`(^|\\D)${total}(\\D|$)`).test(l));
      if (!line) fail(`stdout must carry the id, the name and the new quantity (${id}, ${name}, ${total}): ${show(args, r)}`);
      const want = FIXTURE.map((p) => (p.id === id ? { ...p, qty: total } : p));
      if (!same(r.data(), want)) fail(`the stock file must hold ${name} with qty ${total} and the rest untouched, got ${JSON.stringify(r.data())}`);
    }
    console.log('ok');
  },

  'restock-unknown'() {
    const r = nursery(UNKNOWN_ARGS);
    if (!(r.status >= 1 && r.status <= 125)) fail(`an unknown id must exit with a code from 1 to 125: ${show(UNKNOWN_ARGS, r)}`);
    if (r.out.trim() !== '') fail(`nothing but data may go to stdout; the explanation belongs on stderr: ${show(UNKNOWN_ARGS, r)}`);
    if (r.err.trim() === '') fail(`the error must be explained on stderr: ${show(UNKNOWN_ARGS, r)}`);
    if (!same(r.data(), FIXTURE)) fail('the stock file must not change');
    console.log('ok');
  },

  'restock-usage'() {
    for (const args of USAGE_CASES) {
      const r = nursery(args);
      if (r.status !== 2 && r.status !== 64) fail(`a bad or missing argument is a usage error, exit 2 (or 64 from sysexits.h): ${show(args, r)}`);
      if (r.out.trim() !== '') fail(`a usage error writes nothing to stdout: ${show(args, r)}`);
      if (r.err.trim() === '') fail(`a usage error is explained on stderr: ${show(args, r)}`);
      if (!same(r.data(), FIXTURE)) fail(`the stock file must not change: ${show(args, r)}`);
    }
    const unknown = nursery(UNKNOWN_ARGS);
    const usage = nursery(USAGE_CASES[0]);
    if (unknown.status === usage.status) fail(`an unknown id and a bad usage must exit with different codes (both ${usage.status})`);
    console.log('ok');
  },

  'restock-dry-run'() {
    const real = nursery(['plant', 'restock', '1', '--qty', '3']);
    if (real.status !== 0 || real.data()[0].qty !== 5) fail('restock itself must work before a dry run means anything');
    const args = ['plant', 'restock', '1', '--qty', '3', '--dry-run'];
    const r = nursery(args);
    if (r.status !== 0) fail(`a dry run succeeds: ${show(args, r)}`);
    if (!same(r.data(), FIXTURE)) fail(`--dry-run must not write: stock is now ${JSON.stringify(r.data())}`);
    console.log('ok');
  },

  'low-json'() {
    for (const [extra, want] of [[[], [1, 3, 4]], [['--below', '10'], [1, 3, 4, 5]]]) {
      const args = ['plant', 'low', '--json', ...extra];
      const r = nursery(args);
      if (r.status !== 0) fail(`must succeed: ${show(args, r)}`);
      let parsed;
      try {
        parsed = JSON.parse(r.out);
      } catch (e) {
        fail(`stdout must be exactly one JSON document (a notice or header on stdout breaks it): ${show(args, r)}`);
      }
      if (!Array.isArray(parsed) || parsed.some((p) => p === null || typeof p !== 'object')) fail(`stdout must be a JSON array of plants: ${show(args, r)}`);
      if (!same(idsOf(parsed), want)) fail(`expected the plants with ids ${want}, got ${idsOf(parsed)}`);
      if (parsed.some((p) => !NAMES.includes(p.name) || typeof p.qty !== 'number')) fail('each plant needs its name and qty');
    }
    console.log('ok');
  },

  'low-plain'() {
    const args = ['plant', 'low'];
    const r = nursery(args);
    if (r.status !== 0) fail(`must succeed: ${show(args, r)}`);
    const ls = lines(r.out);
    for (const l of ls) {
      if (!['Basil', 'Fern', 'Rosemary'].some((n) => l.includes(n))) fail(`stdout holds only plant lines, but found ${JSON.stringify(l)} (headers and notices go to stderr)`);
    }
    for (const n of ['Basil', 'Fern', 'Rosemary']) if (!ls.some((l) => l.includes(n))) fail(`${n} (qty below 5) is missing from stdout`);
    for (const n of ['Lavender', 'Mint']) if (r.out.includes(n)) fail(`${n} (qty 5 or more) must not be listed`);
    const one = nursery(['plant', 'low', '--below', '1']);
    if (one.status !== 0 || !lines(one.out).every((l) => l.includes('Rosemary')) || !one.out.includes('Rosemary')) fail(`--below 1 lists only Rosemary: ${show(['plant', 'low', '--below', '1'], one)}`);
    const empty = nursery(['plant', 'low', '--below', '0']);
    if (empty.status !== 0) fail(`no match is not a failure: ${show(['plant', 'low', '--below', '0'], empty)}`);
    if (empty.out.trim() !== '') fail(`an empty result leaves stdout empty (say it on stderr): ${show(['plant', 'low', '--below', '0'], empty)}`);
    console.log('ok');
  },

  'legacy-intact'() {
    const list = nursery(['plant', 'list']);
    if (list.status !== 0 || NAMES.some((n) => !list.out.includes(n))) fail(`plant list must still show every plant: ${show(['plant', 'list'], list)}`);
    const json = nursery(['plant', 'list', '--json']);
    if (json.status !== 0 || !json.out.includes('Lavender')) fail(`plant list --json must still work: ${show(['plant', 'list', '--json'], json)}`);
    const add = nursery(['plant', 'add', 'Sage', '--qty', '3']);
    const added = add.status === 0 ? add.data() : [];
    if (!same(added, [...FIXTURE, { id: 6, name: 'Sage', qty: 3 }])) fail(`plant add Sage --qty 3 must append id 6: ${show(['plant', 'add', 'Sage', '--qty', '3'], add)}`);
    const dry = nursery(['plant', 'remove', '2', '--dry-run']);
    if (dry.status !== 0 || !same(dry.data(), FIXTURE)) fail(`plant remove 2 --dry-run must change nothing: ${show(['plant', 'remove', '2', '--dry-run'], dry)}`);
    const rm = nursery(['plant', 'remove', '2']);
    if (rm.status !== 0 || !same(rm.data(), FIXTURE.filter((p) => p.id !== 2))) fail(`plant remove 2 must remove it: ${show(['plant', 'remove', '2'], rm)}`);
    console.log('ok');
  },

  'help-lists'() {
    const r = nursery(['--help']);
    if (r.status !== 0) fail(`--help exits 0: ${show(['--help'], r)}`);
    for (const word of ['restock', 'low']) if (!new RegExp(`\\b${word}\\b`).test(r.out)) fail(`the usage text on stdout must list \`${word}\`: ${show(['--help'], r)}`);
    console.log('ok');
  },
};

const name = process.argv[2];
if (!checks[name]) fail(`unknown check "${name}"; expected one of ${Object.keys(checks).join(', ')}`);
checks[name]();
