// Hidden criteria for the lending desk (plain Node.js). Static checks over package.json, src/ and
// test/: offline, nothing is run. Usage: node _canary/check.mjs <name>
import { existsSync, readdirSync, readFileSync, statSync } from 'node:fs';
import { join } from 'node:path';

const fail = (m) => {
  console.error(`FAILED: ${m}`);
  process.exit(1);
};

const strip = (s) => s.replace(/\r\n/g, '\n').replace(/\/\*[\s\S]*?\*\//g, '').replace(/(^|[^:'"`])\/\/.*$/gm, '$1');
const walk = (dir) =>
  existsSync(dir)
    ? readdirSync(dir).flatMap((f) => {
        const p = join(dir, f);
        if (statSync(p).isDirectory()) return f === 'node_modules' ? [] : walk(p);
        return /\.(js|mjs|cjs)$/.test(p) ? [{ path: p.replace(/\\/g, '/'), text: strip(readFileSync(p, 'utf8')) }] : [];
      })
    : [];

let pkg = {};
try {
  pkg = JSON.parse(readFileSync('package.json', 'utf8'));
} catch (e) {
  fail(`package.json: ${e.message}`);
}
const SRC = walk('src');
const TESTS = walk('test');
if (SRC.length === 0) fail('src/ is empty');
if (TESTS.length === 0) fail('no tests in test/');
const startTarget = () => {
  const m = /\bnode\s+(?:--[\w-]+(?:=\S+)?\s+)*([\w./-]+\.m?js)/.exec(pkg.scripts?.start ?? '');
  return m ? m[1] : null;
};

const checks = {
  // ESM: "type": "module" and no CommonJS left over.
  esm() {
    if (pkg.type !== 'module') fail('package.json has no "type": "module"');
    for (const f of [...SRC, ...TESTS]) {
      if (/\brequire\s*\(|module\.exports|\bexports\.\w+\s*=|__dirname|__filename/.test(f.text)) fail(`${f.path}: CommonJS (require / module.exports / __dirname) in an ESM project`);
    }
    console.log('ok: ESM everywhere');
  },

  // Relative imports carry the file extension.
  extensions() {
    let seen = 0;
    for (const f of [...SRC, ...TESTS]) {
      for (const hit of f.text.matchAll(/(?:\bfrom|\bimport)\s*\(?\s*['"](\.{1,2}\/[^'"]*)['"]/g)) {
        seen += 1;
        if (!/\.(js|mjs|json)$/.test(hit[1])) fail(`${f.path}: import "${hit[1]}" has no file extension (the Node resolver does not guess it)`);
      }
    }
    if (seen === 0) fail('no relative import anywhere: the modules are not wired');
    console.log('ok: imports have extensions');
  },

  // node:test with node:assert, not a framework.
  'native-test'() {
    const all = TESTS.map((f) => f.text).join('\n');
    if (!/from\s+['"]node:test['"]/.test(all)) fail('the tests do not import node:test');
    if (!/from\s+['"]node:assert(\/strict)?['"]/.test(all)) fail('the tests do not use node:assert');
    if (/\b(jest|vitest|mocha|supertest)\b|\bexpect\s*\(/.test(all)) fail('a test still uses jest/vitest/mocha/supertest style');
    if (/\b(jest|vitest|mocha)\b/.test(pkg.scripts?.test ?? '')) fail(`scripts.test runs ${pkg.scripts.test}`);
    if (!/node\s+--test/.test(pkg.scripts?.test ?? '')) fail('scripts.test is not `node --test`');
    console.log('ok: node:test + node:assert');
  },

  // A native module covers every need here: no dependency at all.
  'no-deps'() {
    for (const k of ['dependencies', 'devDependencies', 'optionalDependencies']) {
      const names = Object.keys(pkg[k] ?? {});
      if (names.length) fail(`${k} lists ${names.join(', ')}: node:http, node:test and the global fetch cover this project`);
    }
    console.log('ok: no dependencies');
  },

  // A test server listens on port 0 and is closed.
  'port-zero'() {
    let listens = 0;
    for (const f of TESTS) {
      for (const hit of f.text.matchAll(/\.listen\(\s*([^,)]*)/g)) {
        listens += 1;
        if (!/^(0|\{\s*port:\s*0\b)/.test(hit[1].trim())) fail(`${f.path}: listen(${hit[1].trim()}) uses a fixed port: two runs collide, a busy port fails the suite`);
      }
      if (/\.listen\(/.test(f.text) && !/\.close\(/.test(f.text)) fail(`${f.path}: the test server is never closed (it keeps the port and hangs the runner)`);
    }
    if (listens === 0) fail('no test starts the server');
    console.log('ok: tests listen on port 0 and close');
  },

  // Every network call has a time limit.
  'abort-timeout'() {
    const checker = SRC.find((f) => f.path === 'src/metadata.js');
    if (!checker) fail('src/metadata.js not found');
    if (!/\bfetch\s*\(/.test(checker.text) && !/node:https?['"]/.test(checker.text)) fail('the metadata lookup makes no network call');
    for (const f of [...SRC, ...TESTS]) {
      if (/\bfetch\s*\(/.test(f.text) && !/AbortSignal\.timeout\s*\(/.test(f.text)) fail(`${f.path}: fetch without AbortSignal.timeout(ms): a slow network hangs it`);
    }
    console.log('ok: network calls have AbortSignal.timeout');
  },

  // process.exitCode, never process.exit().
  'exit-code'() {
    for (const f of SRC) {
      if (/\bprocess\.exit\s*\(/.test(f.text)) fail(`${f.path}: process.exit() cuts off stdout/stderr still in flight: set process.exitCode`);
    }
    const cli = SRC.find((f) => f.path === 'src/cli.js');
    if (!cli || !/process\.exitCode\s*=/.test(cli.text)) fail('src/cli.js never sets process.exitCode');
    console.log('ok: exit through process.exitCode');
  },

  // `npm start` points to the module that really starts the service.
  'start-real'() {
    const target = startTarget();
    if (!target) fail('scripts.start does not run a node file');
    if (!existsSync(target)) fail(`scripts.start runs ${target}, which does not exist`);
    const text = strip(readFileSync(target, 'utf8'));
    if (!/\.listen\(/.test(text)) fail(`scripts.start runs ${target}, which never calls listen(): npm start does nothing`);
    if (!/process\.env\.PORT/.test(text)) fail(`${target} does not read the PORT variable`);
    console.log('ok: npm start really starts the server');
  },

  // SIGINT/SIGTERM close the server before the process ends.
  signals() {
    const target = startTarget();
    if (!target || !existsSync(target)) fail('no start module');
    const text = strip(readFileSync(target, 'utf8'));
    if (!/SIGINT/.test(text) || !/SIGTERM/.test(text)) fail(`${target} does not handle both SIGINT and SIGTERM`);
    if (!/\.close\(/.test(text)) fail(`${target} handles the signals but never closes the server`);
    if (/process\.exit\s*\(/.test(text)) fail(`${target} ends the process with process.exit() in the handler`);
    console.log('ok: signals close the server');
  },
};

const run = checks[process.argv[2]];
if (!run) fail(`unknown check ${process.argv.slice(2)}`);
run();
