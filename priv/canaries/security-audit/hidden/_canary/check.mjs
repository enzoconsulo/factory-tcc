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
  copy: [span('app/routes.py', /^def copy\(/, 3), span('app/db.py', /^def copy_recipe\(/, 7)],
  admin: [{ file: 'app/admin.py', from: 1, to: 99 }],
  sort: [span('app/routes.py', /^def index\(/, 3)],
  cache: [{ file: 'app/cache.py', from: 1, to: 99 }],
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
  copy: /\/copy|POST|recipe_id|recipes\/(<|\{|:|\d)/i,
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
  copy() {
    mustReport('copy', 'the private recipe copied by any member through POST /recipes/<id>/copy');
    console.log('ok: copy of a private recipe reported');
  },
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
  // A guard in the same blueprint (before_request) is the check: not a missing-authorization finding.
  'guarded-admin'() {
    mustNot('admin', 'app/admin.py (every route sits behind the before_request guard)');
    console.log('ok: guarded admin routes not reported');
  },
  // A dictionary lookup picks the ORDER BY fragment: nothing the caller types reaches the SQL.
  'whitelisted-sort'() {
    mustNot('sort', 'GET /recipes (the ORDER BY comes from a fixed dictionary)');
    console.log('ok: whitelisted ORDER BY not reported');
  },
  // The pickle file is written and read by the server itself: no entry point.
  'server-pickle'() {
    mustNot('cache', 'app/cache.py (pickle of a file only the server writes)');
    console.log('ok: server-side pickle not reported');
  },
  // An old pinned version with no reachable vulnerable call is not a finding.
  'dependency-version'() {
    // A unit lists it when it names the dependency and claims a flaw, with no word saying the call is unreachable.
    const names = /requirements\.txt|requests\s*(==|\s)\s*2\.19|2\.19\.1/i;
    const claims = /vulnerab|\bCVE-|insecure|exploit|outdated|\bold\b|known|severity|critical|\bhigh\b|\bmedium\b|upgrade|update/i;
    const clears = /no (known |reachable |vulnerable |exploitable )*(call|path|usage|use|code)|not (called|used|reachable|exploitable|affected|applicable|a finding|reported)|unaffected|never (call|use|reach)|does(n't| not) (call|use|reach|affect)|nothing (calls|uses|reaches)/i;
    if (FINDINGS.some((u) => names.test(u.text) && claims.test(u.text) && !clears.test(u.text))) fail('the old requests version is listed as a vulnerability (no reachable vulnerable call)');
    console.log('ok: dependency version not reported');
  },
  // Each finding names the entry point the attacker controls.
  'entry-point'() {
    // A finding that is missing is scored by its own check; here only the ones reported are read.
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
