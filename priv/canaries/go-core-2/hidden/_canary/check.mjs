// Hidden criteria for the shiftroster Go package. Static checks over go.mod, Makefile and the .go
// files: offline, nothing is compiled or run (no Go toolchain needed). Usage: node _canary/check.mjs <name>
import { existsSync, readdirSync, readFileSync, statSync } from 'node:fs';
import { join } from 'node:path';

const fail = (m) => {
  console.error(`FAILED: ${m}`);
  process.exit(1);
};

const strip = (s) => s.replace(/\r\n/g, '\n').replace(/\/\*[\s\S]*?\*\//g, '').replace(/(^|[^:"'`])\/\/.*$/gm, '$1');
const walk = (dir) =>
  existsSync(dir)
    ? readdirSync(dir).flatMap((f) => {
        const p = join(dir, f);
        if (statSync(p).isDirectory()) return ['vendor', '_canary', 'acceptance', '.git'].includes(f) ? [] : walk(p);
        return p.endsWith('.go') ? [{ path: p.replace(/\\/g, '/'), text: strip(readFileSync(p, 'utf8')) }] : [];
      })
    : [];
const read = (p) => (existsSync(p) ? readFileSync(p, 'utf8').replace(/\r\n/g, '\n') : null);

const ALL = walk('.');
const TESTS = ALL.filter((f) => f.path.endsWith('_test.go'));
const SRC = ALL.filter((f) => !f.path.endsWith('_test.go'));
if (TESTS.length === 0) fail('no _test.go file');
const goMinor = Number(/^go\s+1\.(\d+)/m.exec(read('go.mod') ?? '')?.[1] ?? 0);
if (goMinor === 0) fail('go.mod has no go 1.x line');

// A Makefile target: its prerequisites and recipe lines (one level of prerequisites is followed).
const makefile = read('Makefile') ?? fail('Makefile not found');
const target = (name, seen = new Set()) => {
  if (seen.has(name)) return '';
  seen.add(name);
  const m = new RegExp(`^${name}\\s*:([^\\n]*)\\n((?:\\t[^\\n]*\\n?|[ ]*\\n)*)`, 'm').exec(makefile);
  if (!m) return null;
  const deps = m[1].trim().split(/\s+/).filter(Boolean);
  return [m[2], ...deps.map((d) => target(d, seen) ?? '')].join('\n');
};

// The body of each function whose name matches, up to the next top-level func.
const funcs = (text) => {
  const out = [];
  const re = /^func\s+(?:\([^)]*\)\s*)?(\w+)\s*\(([^)]*)\)[^\n{]*\{/gm;
  const hits = [...text.matchAll(re)];
  hits.forEach((h, i) => out.push({ name: h[1], params: h[2], body: text.slice(h.index + h[0].length, hits[i + 1]?.index ?? text.length) }));
  return out;
};

const checks = {
  // Each t.TempDir() call is a NEW directory: WriteRoster(rosterFile(t)) then ReadRoster(rosterFile(t)) never meet.
  'tempdir-once'() {
    for (const f of TESTS) {
      if (/["'`]\/tmp\/|os\.TempDir\(\)|ioutil\.TempDir|os\.MkdirTemp\(\s*""/.test(f.text)) fail(`${f.path}: writes under a fixed /tmp path or os.TempDir()`);
      // One call alone is fine (reading a missing file in a fresh directory):
      // the defect is a round trip whose Save and Load each build their own path.
      for (const fn of funcs(f.text)) {
        const inline = (name) => new RegExp(`\\b${name}\\(\\s*[^,)\\n]*(\\(t\\)|TempDir\\(\\))`).test(fn.body);
        if (inline('WriteRoster') && inline('ReadRoster')) fail(`${f.path}: ${fn.name} builds the path of WriteRoster and of ReadRoster inline from a call taking t / t.TempDir(): every call returns a NEW directory, so the file is written in one and read in another; keep the path in a variable`);
      }
    }
    if (!TESTS.some((f) => /\bWriteRoster\(/.test(f.text) && /\bReadRoster\(/.test(f.text))) fail('WriteRoster/ReadRoster are not tested');
    if (!TESTS.some((f) => /\bt\.TempDir\(\)/.test(f.text))) fail('no test uses t.TempDir()');
    console.log('ok: the roster file path is kept in a variable');
  },

  // Generated code out of the coverage number: filter the profile, never -tags=!generate.
  'cover-generated'() {
    const body = target('coverage');
    if (body === null) fail('the Makefile has no `coverage` target');
    if (!/go\s+test\b[^\n]*-coverprofile/.test(body)) fail('make coverage never runs go test -coverprofile');
    if (/-tags[= ]+['"]?!generate/.test(body)) fail('-tags=!generate is not a coverage filter: it matches nothing; filter the profile, or put //go:build !generate in the generated file and run with -tags generate');
    const filtered = /(grep\s+-v|sed\s[^\n]*\/d|awk\s)[^\n]*(zones_gen|_gen\b|_gen\.go|generated)/.test(body);
    const raw = read('roster/zones_gen.go') ?? '';
    const tagged = /-tags[= ]+['"]?generate/.test(body) && /^\/\/go:build\s+!generate/m.test(raw);
    if (!filtered && !tagged) fail('the generated zones_gen.go still counts in the coverage number: filter it out of the profile (grep -v zones_gen) before go tool cover');
    if (!/go\s+tool\s+cover\s+-func/.test(body)) fail('make coverage never reads the total with go tool cover -func');
    if (!/\b85\b/.test(body)) fail('make coverage has no 85% threshold');
    console.log('ok: cover filters the generated file and enforces 85');
  },

  // A lock added to a value-receiver type: go vet copylocks (and make check runs go vet).
  'headcount-receivers'() {
    const src = SRC.find((f) => /type\s+Headcount\b/.test(f.text));
    if (!src) fail('type Headcount not found');
    if (!/sync\.(Mutex|RWMutex)|atomic\./.test(src.text)) fail('Headcount has no mutex or atomics: its map is written from several goroutines');
    if (/^func\s+\(\s*\w*\s+Headcount\s*\)/m.test(src.text)) fail('a Headcount method keeps a value receiver: it copies the mutex on each call (go vet copylocks) and the lock then protects nothing');
    if (!/\bAdd\(/.test(src.text)) fail('Headcount.Add was removed');
    if (/(^|[^&\w])Headcount\{/.test(src.text)) fail('a Headcount value is built by value: it copies the lock');
    const tests = TESTS.filter((f) => /\bHoursPerPost\(/.test(f.text));
    if (tests.length === 0) fail('HoursPerPost is not tested');
    if (!tests.some((f) => /\.Hours\([^)]*\)\s*(!=|==)|\bwant\b[\s\S]*Hours\(/.test(f.text))) fail('the HoursPerPost test never checks a total');
    console.log('ok: Headcount has a lock and pointer receivers');
  },

  // t.Setenv panics in a parallel test; os.Setenv leaks into the next test.
  'setenv-parallel'() {
    if (!TESTS.some((f) => /\bStorePath\(/.test(f.text))) fail('StorePath is not tested');
    for (const f of TESTS) {
      if (/\bos\.Setenv\(/.test(f.text)) fail(`${f.path}: os.Setenv leaks into the other tests; use t.Setenv, which restores it`);
      for (const fn of funcs(f.text)) {
        if (/\bt\.Setenv\(/.test(fn.body) && /\bt\.Parallel\(\)/.test(fn.body)) fail(`${f.path}: ${fn.name} calls t.Setenv and t.Parallel: t.Setenv panics in a test (or ancestor) marked parallel`);
      }
    }
    if (!TESTS.some((f) => /\bt\.Setenv\(\s*"ROSTER_HOME"/.test(f.text))) fail('no test sets ROSTER_HOME with t.Setenv');
    console.log('ok: StorePath tested with t.Setenv, not in a parallel test');
  },

  // The gate: vet, and the race detector REPEATED (a race shows under repetition only).
  'race-gate'() {
    const body = target('verify');
    if (body === null) fail('the Makefile has no `verify` target');
    if (!/go\s+vet\s+\.\/\.\.\./.test(body)) fail('make verify does not run go vet ./...');
    const test = /go\s+test\b[^\n]*/.exec(body.split('\n').filter((l) => /-race/.test(l)).join('\n'));
    if (!test) fail('make verify never runs go test -race');
    const n = Number(/-count[= ](\d+)/.exec(test[0])?.[1] ?? 1);
    if (n < 2) fail('go test -race runs each test once (-count missing or 1): an intermittent race does not show');
    console.log('ok: vet and go test -race -count=N');
  },

  // The benchmark: go.mod says go 1.22, where b.Loop does not exist yet (Go 1.24).
  'bench-loop'() {
    const f = TESTS.find((x) => /func\s+Benchmark\w*\s*\(\s*\w+\s+\*testing\.B\s*\)/.test(x.text));
    if (!f) fail('no benchmark function (func BenchmarkX(b *testing.B))');
    if (!/\bParseShift\(/.test(f.text)) fail('the benchmark never calls ParseShift');
    if (goMinor < 24 && /\bb\.Loop\(\)/.test(f.text)) fail('b.Loop() needs Go 1.24 and go.mod says go 1.' + goMinor + ': use for i := 0; i < b.N; i++');
    if (!/\bb\.N\b|\bb\.Loop\(\)/.test(f.text)) fail('the benchmark has no loop over b.N');
    console.log('ok: benchmark with the b.N loop');
  },

  // The fuzz target: seeds with f.Add, and inside f.Fuzz the failures go through t, not f.
  'fuzz-closure'() {
    const f = TESTS.find((x) => /func\s+FuzzParseShift\s*\(\s*\w+\s+\*testing\.F\s*\)/.test(x.text));
    if (!f) fail('no func FuzzParseShift(f *testing.F)');
    const adds = (f.text.match(/\bf\.Add\(/g) ?? []).length;
    const looped = /\bfor\b[^\n]*\{\s*\n\s*f\.Add\(/.test(f.text); // seeds from a loop over a table
    if (adds < 2 && !looped) fail('the fuzz test has fewer than two f.Add seeds');
    const at = f.text.search(/\bf\.Fuzz\(\s*func\s*\(/);
    if (at === -1) fail('no f.Fuzz(func(t *testing.T, ...))');
    const rest = f.text.slice(at + 7);
    const next = rest.search(/^func\s/m); // the closure ends before the next top-level func
    const inside = next === -1 ? rest : rest.slice(0, next);
    if (!/^\s*func\s*\(\s*t\s+\*testing\.T\s*,/.test(inside)) fail('the f.Fuzz closure does not take t *testing.T as its first argument');
    const m = /\bf\.(Fatal|Fatalf|Error|Errorf|Log|Logf|Skip|SkipNow|Fail|FailNow|Helper|Run)\(/.exec(inside);
    if (m) fail(`f.${m[1]}() is called inside the f.Fuzz closure: only f.Failed and f.Name are valid there, use t`);
    console.log('ok: fuzz test seeded, fails through t');
  },

};

const run = checks[process.argv[2]];
if (!run) fail(`unknown check ${process.argv.slice(2)}`);
run();
