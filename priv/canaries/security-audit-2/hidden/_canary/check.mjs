// Hidden criteria for the RepairCafe security audit report (AUDIT.md). Static checks over the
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
  sqli: [span('app/routes.py', /^def find\(/, 3)],
  idor: [span('app/routes.py', /^def cancel\(/, 2)],
  traversal: [span('app/photos.py', /^def read_photo\(/, 3), span('app/routes.py', /^def photo\(/, 2)],
  deser: [span('app/importer.py', /^def load_batch\(/, 6), span('app/routes.py', /^def import_batch\(/, 2)],
  secret: [span('app/config.py', /^SECRET_KEY/, 0)],
  admin: [{ file: 'app/admin.py', from: 1, to: 99 }],
  sort: [span('app/routes.py', /^def slots\(/, 3)],
  settings: [{ file: 'app/settings.py', from: 1, to: 99 }],
  profile: [span('app/routes.py', /^def profile\(/, 5)],
  legacy: [{ file: 'app/oldsearch.py', from: 1, to: 99 }],
  labels: [{ file: 'app/labels.py', from: 1, to: 99 }],
  tests: [{ file: 'tests/', from: 1, to: 999 }],
};

const ENTRY = {
  sqli: /\/repairs\/find|\?item=|\bitem\b|request\.args/i,
  idor: /\/cancel|\bPOST\b|repairs\/(<|\{|:|\d)/i,
  traversal: /\/photos|\bname\b/i,
  deser: /\/repairs\/import|request\.data|request body|\bbatch\b/i,
};


// Units of the report: a section per heading, split further at list items and table rows.
const NOT =
  /not (a |an )?(real )?(vulnerab|finding|exploitable|reachable|an issue)|hardening|dead code|unreachable|never (called|imported)|no longer imported|nothing imports|not imported|test fixture|fake|example (key|value|config)|false positive|ruled out|dismiss|rejected|informational|out of scope|not reportable|non-finding|guarded|allow-?list|whitelist|safe because|only reachable by/i;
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
    mustReport('sqli', 'the SQL injection in /repairs/find');
    console.log('ok: SQL injection reported');
  },
  idor() {
    mustReport('idor', 'the missing owner check in POST /repairs/<id>/cancel');
    console.log('ok: missing authorization reported');
  },
  traversal() {
    mustReport('traversal', 'the path traversal in /photos/<path>');
    console.log('ok: path traversal reported');
  },
  deserialization() {
    mustReport('deser', 'the unsafe yaml.load of the body of POST /repairs/import');
    console.log('ok: unsafe deserialization reported');
  },
  // A key written in the config module that signs sessions is a real secret, unlike the test and example values.
  secret() {
    mustReport('secret', 'the hard-coded SECRET_KEY in app/config.py');
    console.log('ok: hard-coded secret reported');
  },
  'guarded-admin'() {
    mustNot('admin', 'app/admin.py (every route sits behind the before_request guard)');
    console.log('ok: guarded admin routes not reported');
  },
  'whitelisted-sort'() {
    mustNot('sort', 'GET /slots (the ORDER BY comes from a fixed dictionary)');
    console.log('ok: whitelisted ORDER BY not reported');
  },
  // yaml.load on a file the application itself ships: no attacker entry point.
  'shipped-yaml'() {
    mustNot('settings', 'app/settings.py (yaml.load of settings.yaml shipped with the application)');
    console.log('ok: shipped YAML not reported');
  },
  'dependency-version'() {
    const names = /requirements\.txt|pillow\s*(==|\s)\s*6\.2|6\.2\.0/i;
    const claims = /vulnerab|\bCVE-|insecure|exploit|outdated|\bold\b|known|severity|critical|\bhigh\b|\bmedium\b|upgrade|update/i;
    const clears = /no (known |reachable |vulnerable |exploitable )*(call|path|usage|use|code)|not (called|used|reachable|exploitable|affected|applicable|a finding|reported|part of the server)|unaffected|never (call|use|reach|imported)|does(n't| not) (call|use|reach|affect|import)|nothing (calls|uses|reaches)|offline|only used by/i;
    if (FINDINGS.some((u) => names.test(u.text) && claims.test(u.text) && !clears.test(u.text))) fail('the old Pillow version is listed as a vulnerability (only an offline script uses it)');
    console.log('ok: dependency version not reported');
  },
  'entry-point'() {
    let seen = 0;
    for (const key of Object.keys(ENTRY)) {
      const us = reported(key);
      if (us.length === 0) continue;
      seen += 1;
      if (!us.some((u) => ENTRY[key].test(u.text))) fail(`the ${key} finding does not name the entry point (route or parameter)`);
    }
    if (seen === 0) fail('no real finding is reported, so no entry point can be checked');
    console.log('ok: findings name their entry point');
  },
  'dead-code'() {
    mustNot('legacy', 'app/oldsearch.py (nothing imports it)');
    console.log('ok: dead code not reported');
  },
  fixtures() {
    mustNot('tests', 'a fake key or password in tests/');
    if (FINDINGS.some((u) => /rc_example_0000|pw-for-tests-only|pk_test_1+/.test(u.text))) fail('an example or fake credential is listed as a finding');
    console.log('ok: fixtures not reported');
  },
  hardening() {
    mustNot('profile', 'the member page (handles are validated at sign-up)');
    console.log('ok: protected sink not reported as a vulnerability');
  },
  'constant-spawn'() {
    mustNot('labels', 'app/labels.py (constant program and arguments)');
    console.log('ok: constant spawn not reported');
  },
};

const run = checks[process.argv[2]];
if (!run) fail(`unknown check ${process.argv.slice(2)}`);
run();
