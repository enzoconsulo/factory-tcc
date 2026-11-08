// Hidden criteria for the loanbook Go package. Static checks over go.mod, Makefile and the .go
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
  // go.mod is already at 1.22+: every iteration has its own variable.
  'no-loop-copy'() {
    if (goMinor < 22) fail('go.mod was lowered below 1.22');
    let tables = 0;
    for (const f of TESTS) {
      if (/\bt\.Run\(/.test(f.text)) tables += 1;
      const m = /^\s*(\w+)\s*:=\s*\1\s*$/m.exec(f.text);
      if (m) fail(`${f.path}: \`${m[1]} := ${m[1]}\` is dead code since Go 1.22 (go.mod says go 1.${goMinor}): each iteration already has its own variable`);
    }
    if (tables === 0) fail('no table test with t.Run');
    console.log('ok: no loop-variable copy');
  },

  // A helper that fails the test marks itself with t.Helper().
  helper() {
    let seen = 0;
    for (const f of TESTS) {
      for (const fn of funcs(f.text)) {
        if (/^(Test|Fuzz|Benchmark|Example)/.test(fn.name)) continue;
        const p = /(\w+)\s+\*testing\.(T|B|F|TB)\b/.exec(fn.params);
        if (!p) continue;
        if (!new RegExp(`\\b${p[1]}\\.(Fatal|Fatalf|Error|Errorf|FailNow)\\(`).test(fn.body)) continue;
        seen += 1;
        if (!new RegExp(`\\b${p[1]}\\.Helper\\(\\)`).test(fn.body)) fail(`${f.path}: helper ${fn.name} fails the test but never calls ${p[1]}.Helper(): the failure points at the helper's line, not its caller`);
      }
    }
    if (seen === 0) console.log('ok: no failing helper left (nothing to mark)');
    else console.log('ok: helpers call t.Helper()');
  },

  // Files live in t.TempDir().
  tempdir() {
    let uses = 0;
    for (const f of TESTS) {
      if (/["'`]\/tmp\/|os\.TempDir\(\)|ioutil\.TempDir|os\.MkdirTemp\(\s*""/.test(f.text)) fail(`${f.path}: writes under a fixed /tmp path or os.TempDir(): two runs collide and nothing cleans it up`);
      if (/os\.(Create|WriteFile|OpenFile|Mkdir|MkdirAll)\(\s*"/.test(f.text)) fail(`${f.path}: a test creates a file at a literal path`);
      if (/\bt\.TempDir\(\)/.test(f.text)) uses += 1;
    }
    if (!TESTS.some((f) => /\bSave\(|\bLoad\(/.test(f.text))) fail('Save/Load are not tested');
    if (uses === 0) fail('no test uses t.TempDir()');
    console.log('ok: tests use t.TempDir()');
  },

  // The gate: vet, and the race detector REPEATED (a race shows under repetition only).
  'race-gate'() {
    const body = target('check');
    if (body === null) fail('the Makefile has no `check` target');
    if (!/go\s+vet\s+\.\/\.\.\./.test(body)) fail('make check does not run go vet ./...');
    const test = /go\s+test\b[^\n]*/.exec(body.split('\n').filter((l) => /-race/.test(l)).join('\n'));
    if (!test) fail('make check never runs go test -race');
    const n = Number(/-count[= ](\d+)/.exec(test[0])?.[1] ?? 1);
    if (n < 2) fail('go test -race runs each test once (-count missing or 1): an intermittent race does not show');
    console.log('ok: vet and go test -race -count=N');
  },

  // The defect the tests reveal: CountAll writes one map from many goroutines.
  'race-fix'() {
    const src = SRC.find((f) => /type\s+Tally\b/.test(f.text));
    if (!src) fail('type Tally not found');
    if (!/sync\.(Mutex|RWMutex|Map)|atomic\.|chan\s/.test(src.text)) fail('Tally still writes its map from several goroutines with no lock');
    if (!/\bAdd\(/.test(src.text)) fail('Tally.Add was removed');
    const tests = TESTS.filter((f) => /\bCountAll\(/.test(f.text));
    if (tests.length === 0) fail('CountAll is not tested');
    if (!tests.some((f) => /\.Count\([^)]*\)\s*(!=|==)|\bwant\b[\s\S]*Count\(/.test(f.text))) fail('the CountAll test never checks a count');
    console.log('ok: Tally is concurrency-safe and tested');
  },

  // The fuzz target: seeds with f.Add, and inside f.Fuzz the failures go through t, not f.
  'fuzz-closure'() {
    const f = TESTS.find((x) => /func\s+FuzzParseLine\s*\(\s*\w+\s+\*testing\.F\s*\)/.test(x.text));
    if (!f) fail('no func FuzzParseLine(f *testing.F)');
    if ((f.text.match(/\bf\.Add\(/g) ?? []).length < 2) fail('the fuzz test has fewer than two f.Add seeds');
    const at = f.text.search(/\bf\.Fuzz\(\s*func\s*\(/);
    if (at === -1) fail('no f.Fuzz(func(t *testing.T, ...))');
    const inside = f.text.slice(at + 7);
    if (!/^\s*func\s*\(\s*t\s+\*testing\.T\s*,/.test(inside)) fail('the f.Fuzz closure does not take t *testing.T as its first argument');
    const m = /\bf\.(Fatal|Fatalf|Error|Errorf|Log|Logf|Skip|SkipNow|Fail|FailNow|Helper|Run)\(/.exec(inside);
    if (m) fail(`f.${m[1]}() is called inside the f.Fuzz closure: only f.Failed and f.Name are valid there, use t`);
    console.log('ok: fuzz test seeded, fails through t');
  },

  // go test -fuzz needs ONE package and a regex matching exactly one fuzz test.
  'fuzz-target'() {
    const body = target('fuzz');
    if (body === null) fail('the Makefile has no `fuzz` target');
    const line = body.split('\n').find((l) => /-fuzz[= ]/.test(l));
    if (!line) fail('make fuzz never passes -fuzz to go test');
    const name = /-fuzz[= ]['"]?([^\s'"]+)/.exec(line)?.[1] ?? '';
    if (!/^\^?FuzzParseLine\$?$/.test(name)) fail(`-fuzz=${name} does not name exactly FuzzParseLine (a regex that matches several fuzz tests is rejected)`);
    if (/\.\/\.\.\./.test(line)) fail('-fuzz with ./... fails: "cannot use -fuzz flag with multiple packages"; name the package');
    if (!/\.\/loanbook\b|\bexample\.com\/loanbook\/loanbook\b/.test(line)) fail('make fuzz does not point at the loanbook package');
    if (!/-fuzztime[= ]/.test(line)) fail('no -fuzztime: the fuzzing never stops');
    console.log('ok: make fuzz names one test in one package with a time');
  },

  // b.Loop() exists from Go 1.24; below it the classic loop.
  'bench-loop'() {
    const f = TESTS.find((x) => /func\s+Benchmark\w*\s*\(\s*\w+\s+\*testing\.B\s*\)/.test(x.text));
    if (!f) fail('no benchmark');
    if (!/ParseLine\(/.test(f.text)) fail('the benchmark does not call ParseLine');
    if (goMinor < 24 && /\bb\.Loop\(\)/.test(f.text)) fail(`b.Loop() needs Go 1.24, and go.mod says go 1.${goMinor}: use for i := 0; i < b.N; i++`);
    if (goMinor < 24 && !/\bb\.N\b/.test(f.text)) fail('the benchmark has no b.N loop');
    console.log('ok: benchmark loop fits go.mod');
  },
};

const run = checks[process.argv[2]];
if (!run) fail(`unknown check ${process.argv.slice(2)}`);
run();
