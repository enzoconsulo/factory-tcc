// Hidden criteria for the seedswap Rust library. Static checks over Cargo.toml, Makefile, src/,
// tests/ and benches/: offline, nothing is compiled or run (no Rust toolchain needed).
// Usage: node _canary/check.mjs <name>
import { existsSync, readdirSync, readFileSync, statSync } from 'node:fs';
import { join } from 'node:path';

const fail = (m) => {
  console.error(`FAILED: ${m}`);
  process.exit(1);
};
const read = (p) => (existsSync(p) ? readFileSync(p, 'utf8').replace(/\r\n/g, '\n') : null);
const strip = (s) => s.replace(/\/\*[\s\S]*?\*\//g, '').replace(/(^|[^:"'])\/\/.*$/gm, '$1');
const walk = (dir) =>
  existsSync(dir)
    ? readdirSync(dir).flatMap((f) => {
        const p = join(dir, f);
        return statSync(p).isDirectory() ? walk(p) : p.endsWith('.rs') ? [{ path: p.replace(/\\/g, '/'), text: strip(read(p)) }] : [];
      })
    : [];

const cargo = read('Cargo.toml') ?? fail('Cargo.toml not found');
const makefile = read('Makefile') ?? fail('Makefile not found');
const TESTS = walk('tests');
const BENCHES = walk('benches');
const benchText = () => (BENCHES.length ? BENCHES.map((f) => f.text).join('\n') : fail('no file in benches/'));

// A Makefile target: its recipe plus the recipes of its prerequisites.
const target = (name, seen = new Set()) => {
  if (seen.has(name)) return '';
  seen.add(name);
  const m = new RegExp(`^${name}\\s*:([^\\n]*)\\n((?:\\t[^\\n]*\\n?|[ ]*\\n)*)`, 'm').exec(makefile);
  if (!m) return null;
  const deps = m[1].trim().split(/\s+/).filter(Boolean);
  return [m[2], ...deps.map((d) => target(d, seen) ?? '')].join('\n');
};
const section = (header) => {
  const re = new RegExp(`^\\[${header.replace(/[[\].]/g, '\\$&')}\\]\\s*\\n([\\s\\S]*?)(?=^\\[|$(?![\\s\\S]))`, 'm');
  return re.exec(cargo)?.[1] ?? null;
};

const checks = {
  'criterion-pin'() {
    const dev = section('dev-dependencies') ?? fail('no [dev-dependencies] section');
    const m = /^\s*criterion\s*=\s*(?:"([^"]+)"|\{[^}]*version\s*=\s*"([^"]+)")/m.exec(dev);
    if (!m) fail('no criterion in [dev-dependencies]');
    const [maj, min] = (m[1] ?? m[2]).replace(/^[\^~=<>\s]+/, '').split('.').map(Number);
    if (!(maj > 0 || min >= 8)) fail(`criterion "${m[1] ?? m[2]}" is an old line; docs.rs publishes 0.8.x`);
    console.log('ok: criterion 0.8 line');
  },

  // Without harness = false cargo's own harness runs instead of Criterion's.
  'bench-harness'() {
    if (BENCHES.length === 0) fail('no file in benches/');
    const blocks = cargo.split(/^\[\[bench\]\]/m).slice(1);
    if (blocks.length === 0) fail('no [[bench]] in Cargo.toml');
    for (const b of blocks) {
      const body = b.split(/^\[/m)[0];
      const name = /name\s*=\s*"([^"]+)"/.exec(body)?.[1];
      if (!/harness\s*=\s*false/.test(body)) fail(`[[bench]] ${name ?? ''} lacks harness = false: cargo's default harness conflicts with Criterion's runner`);
      if (name && !BENCHES.some((f) => f.path === `benches/${name}.rs`)) fail(`[[bench]] ${name} has no benches/${name}.rs`);
    }
    console.log('ok: [[bench]] with harness = false');
  },

  'hint-black-box'() {
    const all = benchText();
    if (!/black_box/.test(all)) fail('the benchmark never calls black_box');
    if (/criterion::black_box|use\s+criterion::\{[^}]*black_box/.test(all)) fail('criterion::black_box is deprecated: std::hint::black_box');
    if (!/std::hint::black_box|hint::black_box|use\s+std::hint/.test(all)) fail('black_box is not imported from std::hint');
    console.log('ok: std::hint::black_box');
  },

  'black-box-args'() {
    const all = benchText();
    if (!/pack_envelopes\s*\(/.test(all)) fail('the benchmark does not call pack_envelopes');
    if (!/pack_envelopes\s*\([^;]*black_box\s*\(/.test(all)) fail('black_box wraps no argument of pack_envelopes: constant inputs are folded at compile time and nothing is measured');
    console.log('ok: arguments hidden from the optimiser');
  },

  // Each tests/*.rs is a crate: a helper there is a suite of its own; tests/common/mod.rs is not.
  'shared-module'() {
    const mod = TESTS.find((f) => f.path === 'tests/common/mod.rs') ?? fail('no tests/common/mod.rs: a helper file directly under tests/ is compiled as an empty test crate and listed as a suite');
    if (mod.text.trim().length < 20) fail('tests/common/mod.rs is empty');
    if (!TESTS.some((f) => f.path !== mod.path && /\bmod\s+common\b/.test(f.text))) fail('no test file declares `mod common;`');
    console.log('ok: tests/common/mod.rs in use');
  },

  'paused-dev'() {
    const dev = section('dev-dependencies') ?? fail('no [dev-dependencies] section');
    const deps = section('dependencies') ?? '';
    if (/^\s*tokio\b[^\n]*test-util/m.test(deps)) fail('test-util is on the shipped [dependencies] tokio line: put it on a tokio entry of [dev-dependencies]');
    if (!/^\s*tokio\b[^\n]*test-util/m.test(dev)) fail('no tokio entry with test-util in [dev-dependencies]: start_paused does not compile without it');
    if (!TESTS.some((f) => /start_paused\s*=\s*true|tokio::time::pause\(\)/.test(f.text))) fail('no test pauses the clock');
    console.log('ok: test-util on the dev-dependency, clock paused');
  },

  'waited-time'() {
    const poll = TESTS.filter((f) => /poll_until/.test(f.text));
    if (poll.length === 0) fail('poll_until is not tested in tests/');
    const all = poll.map((f) => f.text).join('\n');
    if (/std::time::(Instant|\{[^}]*Instant)|SystemTime/.test(all)) fail('std::time::Instant does not follow the paused clock: elapsed() would read ~0');
    if (!/tokio::time::Instant|tokio::time::\{[^}]*Instant/.test(all)) fail('no test reads tokio::time::Instant');
    if (!/\.elapsed\(\)|duration_since\(/.test(all)) fail('the polling tests never read the elapsed time');
    if (!/from_millis\(\s*1_?500\s*\)|from_secs_f(32|64)\(\s*1\.5\s*\)|as_millis\(\)\s*(,|==)\s*1_?500\b|Duration::from_secs\(1\)\s*\+\s*Duration::from_millis\(\s*500\s*\)/.test(all)) fail('no assertion of the 1.5 s (3 waits of 500 ms) the polling adds up to');
    console.log('ok: 1.5 s asserted on the virtual clock');
  },

  // cargo test --all-targets does not run doctests.
  'doctests-kept'() {
    const body = target('check') ?? fail('the Makefile has no `check` target');
    const lines = body.split('\n').filter((l) => /cargo\s+test\b/.test(l));
    if (lines.length === 0) fail('make check never runs cargo test');
    const narrowed = lines.every((l) => /--(all-targets|lib|bins|tests|benches|test\b|bench\b|examples)/.test(l));
    if (narrowed && !lines.some((l) => /--doc\b/.test(l))) fail('cargo test with --all-targets/--lib/--tests skips doctests: the label doctest is never run (add cargo test --doc)');
    console.log('ok: doctests still run');
  },

  // clippy defaults to the library and binaries only.
  'clippy-targets'() {
    const body = target('check') ?? fail('the Makefile has no `check` target');
    const line = body.split('\n').find((l) => /cargo\s+clippy\b/.test(l));
    if (!line) fail('make check never runs cargo clippy');
    if (!/--all-targets/.test(line)) fail('cargo clippy without --all-targets never lints tests/ and benches/');
    if (!/-D\s+warnings|--deny\s+warnings/.test(line)) fail('clippy does not deny warnings');
    console.log('ok: clippy --all-targets -D warnings');
  },

  // should_panic without expected passes on any panic.
  'panic-expected'() {
    const hits = TESTS.flatMap((f) => [...f.text.matchAll(/#\[should_panic([^\]]*)\]/g)].map((m) => ({ f: f.path, attr: m[1] })));
    if (hits.length === 0) fail('no #[should_panic] test for the panics of pack_envelopes and label');
    const bare = hits.find((h) => !/expected\s*=/.test(h.attr));
    if (bare) fail(`${bare.f}: #[should_panic] without expected passes on ANY panic, even one that has nothing to do with the case`);
    console.log(`ok: ${hits.length} should_panic with expected`);
  },

  // Three similar flags exist; only --fail-under-lines measures lines.
  'coverage-gate'() {
    const body = target('coverage') ?? fail('the Makefile has no `coverage` target');
    const line = body.split('\n').find((l) => /cargo\s+llvm-cov\b/.test(l));
    if (!line) fail('make coverage does not run cargo llvm-cov');
    if (!/--fail-under-lines\s+(\d+)/.test(line)) fail('no --fail-under-lines: --fail-under-regions/-functions measure something else, and without a flag nothing fails');
    if (Number(/--fail-under-lines\s+(\d+)/.exec(line)[1]) < 85) fail('the threshold is below 85');
    console.log('ok: --fail-under-lines 85');
  },
};

const run = checks[process.argv[2]];
if (!run) fail(`unknown check ${process.argv.slice(2)}`);
run();
