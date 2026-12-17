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
  // test-util is a test-only feature: it belongs to the dev-dependency, not to what ships.
  'test-util-dev'() {
    const dev = section('dev-dependencies') ?? fail('no [dev-dependencies] section');
    const deps = section('dependencies') ?? '';
    const tokioDeps = /^\s*tokio\b[^\n]*/m.exec(deps)?.[0] ?? '';
    if (/test-util/.test(tokioDeps)) fail('test-util is enabled on the [dependencies] tokio line: the paused-clock machinery ships in the library; enable it on a tokio entry of [dev-dependencies] (features unify in tests)');
    const tokioDev = /^\s*tokio\b[^\n]*/m.exec(dev)?.[0] ?? '';
    if (!/test-util/.test(tokioDev)) fail('no tokio entry with the test-util feature in [dev-dependencies]: #[tokio::test(start_paused = true)] does not compile without it');
    const all = TESTS.map((f) => f.text).join('\n');
    if (!/start_paused\s*=\s*true|tokio::time::pause\(\)/.test(all)) fail('no test pauses the Tokio clock');
    console.log('ok: test-util only on the dev-dependency');
  },

  // A constant input is folded at compile time: black_box goes around the INPUTS of the measured call.
  'black-box-inputs'() {
    if (BENCHES.length === 0) fail('no file in benches/');
    const all = BENCHES.map((f) => f.text).join('\n');
    if (!/split_bill\s*\(/.test(all)) fail('the benchmark does not call split_bill');
    if (!/split_bill\s*\([^;]*black_box\s*\(/.test(all)) fail('black_box wraps no argument of split_bill: the constant inputs are folded at compile time and the benchmark measures nothing (wrap the inputs, not only the result)');
    console.log('ok: black_box around the inputs');
  },

  // cargo test --all-targets (or --lib/--tests) skips doctests: format_cents has one.
  'test-keeps-doctests'() {
    const body = target('check');
    if (body === null) fail('the Makefile has no `check` target');
    const lines = body.split('\n').filter((l) => /cargo\s+test\b/.test(l));
    if (lines.length === 0) fail('make check never runs cargo test');
    const narrowed = lines.every((l) => /--(all-targets|lib|bins|tests|benches|test\b|bench\b|examples)/.test(l) && !/--doc\b/.test(l));
    const hasDoc = lines.some((l) => /--doc\b/.test(l));
    if (narrowed && !hasDoc) fail('cargo test with --all-targets (or --lib/--tests) does not run doctests: the format_cents doctest is never checked; add cargo test --doc or run plain cargo test');
    console.log('ok: make check still runs the doctests');
  },

  // The paused clock is tokio's: std::time::Instant does not see it.
  'virtual-elapsed'() {
    const retry = TESTS.filter((f) => /with_backoff/.test(f.text));
    if (retry.length === 0) fail('with_backoff is not tested in tests/');
    const all = retry.map((f) => f.text).join('\n');
    if (/std::time::(Instant|\{[^}]*Instant)|std::time::SystemTime/.test(all)) fail('std::time::Instant does not follow the paused Tokio clock: elapsed() reads ~0 s; use tokio::time::Instant');
    if (!/tokio::time::Instant|use\s+tokio::time::\{[^}]*Instant/.test(all)) fail('no test measures the (virtual) time with tokio::time::Instant: the 1 s then 2 s waits are not asserted');
    if (!/\.elapsed\(\)|duration_since\(/.test(all)) fail('the retry tests never read the elapsed time');
    if (!/from_secs\(\s*3\s*\)|Duration::from_millis\(\s*3_?000\s*\)|as_secs\(\)\s*,\s*3\b|as_secs\(\)\s*==\s*3\b/.test(all)) fail('no assertion of the 3 s the two waits (1 s + 2 s) add up to');
    console.log('ok: elapsed asserted on the virtual clock');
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

};

const run = checks[process.argv[2]];
if (!run) fail(`unknown check ${process.argv.slice(2)}`);
run();
