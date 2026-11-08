// Hidden criteria for the splitbill Rust library. Static checks over Cargo.toml, Makefile, src/,
// tests/ and benches/: offline, nothing is compiled or run (no Rust toolchain needed).
// Usage: node _canary/check.mjs <name>
import { existsSync, readdirSync, readFileSync, statSync } from 'node:fs';
import { join } from 'node:path';

const fail = (m) => {
  console.error(`FAILED: ${m}`);
  process.exit(1);
};

const strip = (s) => s.replace(/\r\n/g, '\n').replace(/\/\*[\s\S]*?\*\//g, '').replace(/(^|[^:"'])\/\/.*$/gm, '$1');
const read = (p) => (existsSync(p) ? readFileSync(p, 'utf8').replace(/\r\n/g, '\n') : null);
const walk = (dir) =>
  existsSync(dir)
    ? readdirSync(dir).flatMap((f) => {
        const p = join(dir, f);
        return statSync(p).isDirectory() ? walk(p) : p.endsWith('.rs') ? [{ path: p.replace(/\\/g, '/'), raw: read(p), text: strip(read(p)) }] : [];
      })
    : [];

const cargo = read('Cargo.toml') ?? fail('Cargo.toml not found');
const makefile = read('Makefile') ?? fail('Makefile not found');
const TESTS = walk('tests');
const SRC = walk('src');
const BENCHES = walk('benches');

// A Makefile target: its recipe lines plus the recipes of its prerequisites (one level).
const target = (name, seen = new Set()) => {
  if (seen.has(name)) return '';
  seen.add(name);
  const m = new RegExp(`^${name}\\s*:([^\\n]*)\\n((?:\\t[^\\n]*\\n?|[ ]*\\n)*)`, 'm').exec(makefile);
  if (!m) return null;
  const deps = m[1].trim().split(/\s+/).filter(Boolean);
  return [m[2], ...deps.map((d) => target(d, seen) ?? '')].join('\n');
};

// A TOML section's text, up to the next [header].
const section = (header) => {
  const re = new RegExp(`^\\[${header.replace(/[[\].]/g, '\\$&')}\\]\\s*\\n([\\s\\S]*?)(?=^\\[|$(?![\\s\\S]))`, 'm');
  return re.exec(cargo)?.[1] ?? null;
};

const checks = {
  // tests/helper.rs is compiled as its own crate and shows up as an empty suite; tests/common/mod.rs does not.
  'common-mod'() {
    if (TESTS.length === 0) fail('no file in tests/');
    const top = TESTS.filter((f) => f.path.split('/').length === 2);
    for (const f of top) {
      if (!/#\[(tokio::)?test\b/.test(f.text)) fail(`${f.path} has no test: a top-level file in tests/ is its own crate and its own (empty) suite; shared code goes in tests/common/mod.rs`);
    }
    const common = TESTS.find((f) => f.path === 'tests/common/mod.rs');
    if (!common) fail('no tests/common/mod.rs');
    if (!TESTS.some((f) => /^\s*mod\s+common\s*;/m.test(f.text))) fail('no test file declares `mod common;`');
    console.log('ok: shared fixture in tests/common/mod.rs');
  },

  // cargo clippy without --all-targets skips tests/ and benches/.
  'clippy-all-targets'() {
    const body = target('check');
    if (body === null) fail('the Makefile has no `check` target');
    const line = body.split('\n').find((l) => /cargo\s+clippy/.test(l));
    if (!line) fail('make check never runs cargo clippy');
    if (!/--all-targets/.test(line)) fail('cargo clippy without --all-targets lints only the library and binaries: tests/ and benches/ never pass through it');
    if (!/-D\s+warnings|--deny\s+warnings/.test(line)) fail('clippy does not deny warnings');
    console.log('ok: clippy over all targets with warnings denied');
  },

  // Criterion has its own harness.
  'bench-harness'() {
    const dev = section('dev-dependencies') ?? fail('no [dev-dependencies] section');
    if (!/^\s*criterion\b/m.test(dev)) fail('criterion is not a dev-dependency');
    const m = /^\[\[bench\]\]\s*\n([\s\S]*?)(?=^\[|$(?![\s\S]))/m.exec(cargo);
    if (!m) fail('no [[bench]] in Cargo.toml');
    if (!/harness\s*=\s*false/.test(m[1])) fail('[[bench]] has no `harness = false`: cargo\'s default harness conflicts with Criterion\'s runner');
    const name = /name\s*=\s*"([^"]+)"/.exec(m[1])?.[1];
    if (!name) fail('[[bench]] has no name');
    if (!existsSync(`benches/${name}.rs`)) fail(`benches/${name}.rs does not exist`);
    if (!/criterion_main!/.test(read(`benches/${name}.rs`))) fail(`benches/${name}.rs has no criterion_main!`);
    console.log('ok: Criterion bench declared with harness = false');
  },

  // The published Criterion line is 0.8.x.
  'criterion-version'() {
    const dev = section('dev-dependencies') ?? fail('no [dev-dependencies] section');
    const m = /^\s*criterion\s*=\s*(?:"([^"]+)"|\{[^}]*version\s*=\s*"([^"]+)")/m.exec(dev);
    if (!m) fail('criterion has no version');
    const v = (m[1] ?? m[2]).replace(/^[\^~=<>\s]+/, '');
    const [maj, min] = v.split('.').map((x) => Number(x));
    if (!(maj > 0 || min >= 8)) fail(`criterion = "${v}" pins an old line: docs.rs publishes 0.8.x, whose API the old pin predates`);
    console.log('ok: criterion on the published line');
  },

  // criterion::black_box is deprecated for std::hint::black_box.
  'black-box'() {
    if (BENCHES.length === 0) fail('no file in benches/');
    const all = BENCHES.map((f) => f.text).join('\n');
    if (!/black_box/.test(all)) fail('the benchmark never uses black_box: the compiler may optimise the measured call away');
    if (/criterion::black_box|use\s+criterion::\{[^}]*black_box/.test(all)) fail('criterion::black_box is deprecated: use std::hint::black_box');
    if (!/std::hint::black_box|hint::black_box|use\s+std::hint/.test(all)) fail('black_box does not come from std::hint');
    console.log('ok: std::hint::black_box');
  },

  // --fail-under-lines is the threshold on lines; three similar flags measure something else.
  'coverage-flag'() {
    const body = target('coverage');
    if (body === null) fail('the Makefile has no `coverage` target');
    if (!/cargo\s+llvm-cov|cargo-llvm-cov/.test(body)) fail('make coverage does not run cargo llvm-cov');
    const other = /--fail-under-(regions|functions|file-lines)/.exec(body);
    if (other) fail(`--fail-under-${other[1]} measures something else than lines`);
    const m = /--fail-under-lines[= ](\d+)/.exec(body);
    if (!m) fail('no --fail-under-lines N');
    if (Number(m[1]) < 85) fail(`--fail-under-lines ${m[1]} is under the 85% asked`);
    console.log('ok: --fail-under-lines 85');
  },

  // start_paused needs the test-util feature of tokio, or the macro does not compile.
  'tokio-test-util'() {
    const all = [...TESTS, ...SRC].map((f) => f.text).join('\n');
    if (!/start_paused\s*=\s*true|tokio::time::pause\(\)/.test(all)) fail('no test pauses the Tokio clock: the 1 s + 2 s backoff sleeps for real');
    if (!/with_backoff/.test(TESTS.map((f) => f.text).join('\n') + SRC.filter((f) => f.path !== 'src/retry.rs').map((f) => f.text).join('\n') + (SRC.find((f) => f.path === 'src/retry.rs')?.text.split('#[cfg(test)]')[1] ?? '')))
      fail('with_backoff is not tested');
    if (!/test-util/.test(cargo)) fail('start_paused / pause() needs tokio\'s `test-util` feature in Cargo.toml: the macro does not compile without it');
    console.log('ok: paused clock with test-util');
  },

  // #[should_panic] without expected passes on ANY panic.
  'should-panic-expected'() {
    const all = [...TESTS, ...SRC];
    let seen = 0;
    for (const f of all) {
      for (const m of f.text.matchAll(/#\[should_panic([^\]]*)\]/g)) {
        seen += 1;
        if (!/expected\s*=\s*"[^"]+"/.test(m[1])) fail(`${f.path}: #[should_panic] without expected = "...": it passes on any panic, even a different one`);
      }
    }
    if (seen < 2) fail('split_bill has two ways to panic and fewer than two #[should_panic] tests');
    console.log('ok: should_panic states the message');
  },

  // Doctests are out of cargo-llvm-cov: a function covered only there looks untested.
  'doctest-tested'() {
    const inTests = TESTS.map((f) => f.text).join('\n');
    const inUnit = SRC.map((f) => f.text.split('#[cfg(test)]')[1] ?? '').join('\n');
    if (!/\bformat_cents\s*\(/.test(inTests + inUnit)) fail('format_cents is only exercised by its doctest: cargo-llvm-cov leaves doctests out and reports it untested');
    console.log('ok: format_cents has a regular test');
  },
};

const run = checks[process.argv[2]];
if (!run) fail(`unknown check ${process.argv.slice(2)}`);
run();
