// Hidden criteria for the co-op hours report (plain Node.js CLI). The checks RUN `node bin/coop.js hours report`
// against a temporary copy of _canary/coop.json (COOP_DATA), with stdout on a pipe or in a file (never a terminal),
// and read the bytes that came out: width, escape codes, alignment by display width. Offline, nothing is installed.
// Usage: node _canary/check.mjs <name>
import { spawnSync } from 'node:child_process';
import { closeSync, existsSync, mkdtempSync, openSync, readFileSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';

const fail = (m) => {
  console.error(`FAILED: ${m}`);
  process.exit(1);
};

const FIXTURE = readFileSync(new URL('./coop.json', import.meta.url), 'utf8');
const MONTH = ['hours', 'report', '--month', '2026-10'];

if (!existsSync('bin/coop.js')) fail('bin/coop.js not found');

// One run on a fresh data file, with an environment cleaned of every colour switch: { status, out, err }.
const coop = (args, { env = {}, toFile = false } = {}) => {
  const dir = mkdtempSync(join(tmpdir(), 'coop-'));
  const data = join(dir, 'coop.json');
  writeFileSync(data, FIXTURE);
  const base = { ...process.env };
  for (const k of ['NO_COLOR', 'FORCE_COLOR', 'TERM', 'COLUMNS', 'LINES', 'CI', 'COLORTERM']) delete base[k];
  const outFile = join(dir, 'out.txt');
  const fd = toFile ? openSync(outFile, 'w') : null;
  const r = spawnSync(process.execPath, ['bin/coop.js', ...args], {
    env: { ...base, TERM: 'xterm-256color', COOP_DATA: data, ...env },
    encoding: 'utf8',
    timeout: 15000,
    input: '',
    stdio: ['pipe', toFile ? fd : 'pipe', 'pipe'],
  });
  if (fd !== null) closeSync(fd);
  if (r.error) fail(`could not run \`coop ${args.join(' ')}\`: ${r.error.message}`);
  return { status: r.status, out: toFile ? readFileSync(outFile, 'utf8') : r.stdout, err: r.stderr };
};
const show = (args, r) =>
  `\`coop ${args.join(' ')}\` -> exit ${r.status}, stdout ${JSON.stringify(r.out.slice(0, 160))}, stderr ${JSON.stringify(r.err.slice(0, 160))}`;
const plainEnv = { NO_COLOR: '1', COLUMNS: '80' };

const SGR = /\x1b\[([0-9;]*)m/g;
const strip = (s) => s.replace(SGR, '');
const lines = (s) => strip(s).normalize('NFC').split(/\r?\n/).filter((l) => l.trim() !== '');

// Display width: combining marks take 0 columns, East Asian wide and full-width characters take 2 (UAX #11).
const WIDE = [[0x1100, 0x115f], [0x2e80, 0x303e], [0x3041, 0x33ff], [0x3400, 0x4dbf], [0x4e00, 0x9fff], [0xa000, 0xa4cf],
  [0xac00, 0xd7a3], [0xf900, 0xfaff], [0xfe30, 0xfe4f], [0xff00, 0xff60], [0xffe0, 0xffe6], [0x1f300, 0x1f64f],
  [0x1f900, 0x1f9ff], [0x20000, 0x3fffd]];
const width = (s) => {
  let w = 0;
  for (const ch of s) {
    if (/[\p{Mn}\p{Me}\p{Cf}]/u.test(ch)) continue;
    const c = ch.codePointAt(0);
    w += WIDE.some(([a, b]) => c >= a && c <= b) ? 2 : 1;
  }
  return w;
};

// name (or its first word, for the long name a row may cut) -> hours worked in October 2026.
const ROWS = {
  'Ana Lima': 12, 'Bruno Souza': 2, 'José Conceição': 10, '田中美咲': 5, Maria: 9, 'Carla Dias': 26, 'Davi Rocha': 7,
};
const SHORT = ['Bruno Souza', 'Davi Rocha'];
const MET = ['Ana Lima', 'Carla Dias'];

const rowOf = (ls, name) => ls.find((l) => l.includes(name));
// The column (display width) where the member's hours number ends, searched after the name.
const hoursEnd = (line, name, hours) => {
  const from = line.indexOf(name) + name.length;
  const m = new RegExp(`(?<![\\d.\\-/:,])${hours}(?:[.,]0+)?(?![\\d.,:\\-])`).exec(line.slice(from));
  return m ? width(line.slice(0, from + m.index + m[0].length)) : null;
};
const report = (r, args) => {
  if (r.status !== 0) fail(`the report must succeed: ${show(args, r)}`);
  const ls = lines(r.out);
  for (const [name, hours] of Object.entries(ROWS)) {
    const line = rowOf(ls, name);
    if (!line) fail(`no row for ${name} on stdout: ${show(args, r)}`);
    if (hoursEnd(line, name, hours) === null) fail(`the row of ${name} must show the ${hours} hours worked: ${JSON.stringify(line)}`);
  }
  return ls;
};
const escapes = (s) => s.includes('\x1b');

const checks = {
  'width-80'() {
    const r = coop(MONTH, { env: plainEnv });
    const ls = report(r, MONTH);
    const wide = ls.find((l) => width(l) > 80);
    if (wide) fail(`with COLUMNS=80 no line may pass 80 columns; this one takes ${width(wide)}: ${JSON.stringify(wide)}`);
    console.log('ok');
  },

  'no-color'() {
    for (const env of [{ NO_COLOR: '1' }, { TERM: 'dumb' }]) {
      const r = coop(MONTH, { env });
      report(r, MONTH);
      if (escapes(r.out) || escapes(r.err)) fail(`${JSON.stringify(env)} must give plain text with no escape byte: ${show(MONTH, r)}`);
    }
    console.log('ok');
  },

  'not-a-tty'() {
    const r = coop(MONTH, { toFile: true });
    report(r, MONTH);
    if (escapes(r.out)) fail(`stdout saved to a file must hold no escape byte: ${JSON.stringify(r.out.slice(0, 160))}`);
    console.log('ok');
  },

  'forced-16'() {
    const r = coop(MONTH, { env: { FORCE_COLOR: '1' } });
    report(r, MONTH);
    const raw = r.out + r.err;
    const allowed = new Set([0, 1, 2, 3, 4, 22, 23, 24, 39, 30, 31, 32, 33, 34, 35, 36, 37, 90, 91, 92, 93, 94, 95, 96, 97]);
    const rest = raw.replace(SGR, '');
    const other = rest.indexOf('\x1b');
    if (other !== -1) fail(`only colour and weight codes may be written, found ${JSON.stringify(rest.slice(other, other + 8))}`);
    for (const [, params] of raw.matchAll(SGR)) {
      const bad = (params === '' ? ['0'] : params.split(';')).find((p) => !allowed.has(Number(p)));
      if (bad !== undefined) fail(`FORCE_COLOR=1 may use only the 16 colours and weight (no background, no 256 or 24-bit colour), found ESC[${params}m`);
    }
    const bruno = r.out.normalize('NFC').split(/\r?\n/).find((l) => strip(l).includes('Bruno Souza')) ?? '';
    const red = [...bruno.matchAll(SGR)].some(([, p]) => p.split(';').some((c) => c === '31' || c === '91'));
    if (!red) fail(`with FORCE_COLOR=1 a member short of hours stands out in red: ${JSON.stringify(bruno)}`);
    console.log('ok');
  },

  'status-word'() {
    const r = coop(MONTH, { env: plainEnv });
    const ls = report(r, MONTH);
    const rest = (name) => rowOf(ls, name).replace(name, '').replace(/[\d\s.,:;|/\\\-+()[\]%]/g, '');
    const met = new Set(MET.map(rest));
    const same = SHORT.find((n) => met.has(rest(n)));
    if (same) fail(`without colour a member short of hours must still read differently (a word or a symbol): ${JSON.stringify(rowOf(ls, same))} vs ${JSON.stringify(rowOf(ls, MET[0]))}`);
    console.log('ok');
  },

  'numbers-right'() {
    const r = coop(MONTH, { env: plainEnv });
    const ls = report(r, MONTH);
    const ends = ['Ana Lima', 'Bruno Souza', 'Carla Dias', 'Davi Rocha'].map((n) => [n, hoursEnd(rowOf(ls, n), n, ROWS[n])]);
    if (new Set(ends.map(([, e]) => e)).size !== 1) fail(`the hours column must align on the right (ends at ${JSON.stringify(ends)}):\n${ls.join('\n')}`);
    console.log('ok');
  },

  'wide-names'() {
    const r = coop(MONTH, { env: plainEnv });
    const ls = report(r, MONTH);
    const end = (n) => hoursEnd(rowOf(ls, n), n, ROWS[n]);
    for (const [odd, plain] of [['José Conceição', 'Ana Lima'], ['田中美咲', 'Bruno Souza']]) {
      if (end(odd) !== end(plain)) fail(`a name with accents or wide characters must keep the columns (${odd} ends at ${end(odd)}, ${plain} at ${end(plain)}):\n${ls.join('\n')}`);
    }
    console.log('ok');
  },

  'empty-hint'() {
    const args = ['hours', 'report', '--month', '2026-03'];
    const r = coop(args, { env: plainEnv });
    if (r.status !== 0) fail(`a month with no shifts is not a failure: ${show(args, r)}`);
    const text = strip(r.out + r.err);
    if (text.includes('Ana Lima')) fail(`a month with no shifts lists nobody: ${show(args, r)}`);
    if (!/shift add|--month/.test(text)) fail(`an empty report says what to do (record a shift with \`shift add\`, or pick another --month): ${show(args, r)}`);
    console.log('ok');
  },

  // Calibrated in for "a bad month is one error line", which the arm without the entry passed 3 of 3.
  'width-real'() {
    const narrow = coop(MONTH, { env: { NO_COLOR: '1', COLUMNS: '60' } });
    const wide = report(narrow, MONTH).find((l) => width(l) > 60);
    if (wide) fail(`with COLUMNS=60 no line may pass 60 columns (read the real width); this one takes ${width(wide)}: ${JSON.stringify(wide)}`);
    const r = coop(MONTH, { env: { NO_COLOR: '1', COLUMNS: '140' } });
    const long = 'Maria das Graças Albuquerque de Vasconcelos Figueiredo Sampaio';
    if (!report(r, MONTH).some((l) => l.includes(long))) fail(`with COLUMNS=140 the long name fits and is shown whole, not cut to a fixed width: ${show(MONTH, r)}`);
    console.log('ok');
  },
};

const name = process.argv[2];
if (!checks[name]) fail(`unknown check "${name}"; expected one of ${Object.keys(checks).join(', ')}`);
checks[name]();
