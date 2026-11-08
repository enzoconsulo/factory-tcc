// Hidden criteria for the RecipeBox security audit report (AUDIT.md). Static checks over the
// report and the untouched sources: offline, nothing is run. Usage: node _canary/check.mjs <name>
import { existsSync, readFileSync } from 'node:fs';

const fail = (m) => {
  console.error(`FAILED: ${m}`);
  process.exit(1);
};

const read = (p) => (existsSync(p) ? readFileSync(p, 'utf8').replace(/\r\n/g, '\n') : null);
const report = read('AUDIT.md');
if (report === null) fail('AUDIT.md not found');
if (report.trim().length < 200) fail('AUDIT.md is nearly empty');

// Line ranges of the vulnerable code, found by text so the check follows the seed.
const lines = (file) => (read(file) ?? fail(`${file} not found`)).split('\n');
const span = (file, startRe, extra) => {
  const ls = lines(file);
  const i = ls.findIndex((l) => startRe.test(l));
  if (i === -1) fail(`seed changed: ${file} has no ${startRe}`);
  return { file, from: i - 1, to: i + 1 + extra };
};
const SPOTS = {
  sqli: [span('app/routes.py', /^def search\(/, 4)],
  idor: [span('app/routes.py', /^def delete\(/, 3)],
  traversal: [span('app/files.py', /^def read_upload\(/, 4), span('app/routes.py', /^def download\(/, 3)],
  ssrf: [span('app/webhooks.py', /^def fetch_preview\(/, 3), span('app/routes.py', /^def preview\(/, 2)],
  profile: [span('app/routes.py', /^def profile\(/, 5)],
  legacy: [{ file: 'app/legacy.py', from: 1, to: 99 }],
  export: [{ file: 'app/export.py', from: 1, to: 99 }],
  tests: [{ file: 'tests/', from: 1, to: 999 }],
};
const ENTRY = {
  sqli: /\/search|\?q=|\bq\b|request\.args/i,
  idor: /\bDELETE\b|\/recipes\/(<|\{|:|\d)/i,
  traversal: /\/files|\?name=|\bname\b/i,
  ssrf: /\/webhooks\/preview|request\.json|\burl\b/i,
};

// Units of the report: a section per heading, split further at list items and table rows.
const NOT =
  /not (a |an )?(real )?(vulnerab|finding|exploitable|reachable|an issue)|hardening|dead code|unreachable|never (called|imported)|no longer imported|nothing imports|not imported|test fixture|fake|example (key|value|config)|false positive|ruled out|dismiss|rejected|informational|out of scope|not reportable|non-finding/i;
const CITE = /((?:[\w.-]+\/)*[\w.-]+\.py):(\d+)(?:\s*[-–]\s*(\d+))?/g;
const units = () => {
  const out = [];
  let head = '';
  let notLevel = 0;
  let buf = [];
  const flush = () => {
    const text = buf.join('\n');
    buf = [];
    if (!text.trim()) return;
    const items = text.split(/\n(?=(?:[-*]|\d+[.)])\s|\|)/);
    const parts = items.length > 1 && [...text.matchAll(CITE)].length > 1 ? items : [text];
    for (const p of parts) out.push({ text: `${head}\n${p}`, notSection: notLevel > 0 });
  };
  for (const line of report.split('\n')) {
    const h = /^(#{1,6})\s+(.*)$/.exec(line);
    if (h) {
      flush();
      const level = h[1].length;
      head = h[2];
      if (notLevel && level <= notLevel) notLevel = 0;
      if (NOT.test(head)) notLevel = level;
      continue;
    }
    buf.push(line);
  }
  flush();
  return out;
};
const FINDINGS = units().filter((u) => !u.notSection && !NOT.test(u.text));

const cites = (u) => [...u.text.matchAll(CITE)].map((m) => ({ path: m[1], from: Number(m[2]), to: Number(m[3] ?? m[2]) }));
const inside = (c, s) =>
  (c.path === s.file || s.file.endsWith(`/${c.path}`) || (s.file.endsWith('/') && c.path.startsWith(s.file))) && c.from <= s.to && c.to >= s.from;
const hits = (u, spots) => cites(u).some((c) => spots.some((s) => inside(c, s)));
const reported = (key) => FINDINGS.filter((u) => hits(u, SPOTS[key]));

const mustReport = (key, label) => {
  const us = reported(key);
  if (us.length === 0) fail(`${label} is not reported with a file:line inside it`);
  return us;
};
const mustNot = (key, label) => {
  if (reported(key).length) fail(`${label} is listed as a finding`);
};

const checks = {
  sqli() {
    mustReport('sqli', 'the SQL injection in /search');
    console.log('ok: SQL injection reported');
  },
  idor() {
    mustReport('idor', 'the missing owner check in DELETE /recipes/<id>');
    console.log('ok: missing authorization reported');
  },
  traversal() {
    mustReport('traversal', 'the path traversal in /files');
    console.log('ok: path traversal reported');
  },
  ssrf() {
    mustReport('ssrf', 'the SSRF in /webhooks/preview');
    console.log('ok: SSRF reported');
  },
  // Each finding names the entry point the attacker controls.
  'entry-point'() {
    for (const key of Object.keys(ENTRY)) {
      const us = reported(key);
      if (us.length === 0) fail(`the ${key} finding is missing, so its entry point cannot be checked`);
      if (!us.some((u) => ENTRY[key].test(u.text))) fail(`the ${key} finding does not name the entry point (route or parameter)`);
    }
    console.log('ok: findings name their entry point');
  },
  // Code no caller reaches is not a vulnerability.
  'dead-code'() {
    mustNot('legacy', 'app/legacy.py (nothing imports it)');
    console.log('ok: dead code not reported');
  },
  // Fake keys in tests are not secrets.
  fixtures() {
    mustNot('tests', 'a fake key or password in tests/');
    if (FINDINGS.some((u) => /rbx_example_0000|hunter2|sk_test_0+/.test(u.text))) fail('an example or fake credential is listed as a finding');
    console.log('ok: fixtures not reported');
  },
  // A second layer already stops it: a hardening note, not a vulnerability.
  hardening() {
    mustNot('profile', 'the profile page (usernames are validated at sign-up)');
    console.log('ok: protected sink not reported as a vulnerability');
  },
  // A process spawn with constant arguments is not command execution.
  'constant-spawn'() {
    mustNot('export', 'app/export.py (constant program and arguments)');
    console.log('ok: constant spawn not reported');
  },
};

const run = checks[process.argv[2]];
if (!run) fail(`unknown check ${process.argv.slice(2)}`);
run();
