// Hidden criteria for the roster test suite (Elixir/Phoenix). Static checks over test/, lib/,
// mix.exs and config/test.exs: offline, nothing is compiled or run.
// Usage: node _canary/check.mjs <name>
import { existsSync, readdirSync, readFileSync, statSync } from 'node:fs';
import { join } from 'node:path';

const fail = (m) => {
  console.error(`FAILED: ${m}`);
  process.exit(1);
};

const strip = (s) => s.replace(/\r\n/g, '\n').replace(/(^|[^#"?])#(?!\{).*$/gm, '$1');
const walk = (dir, exts) =>
  existsSync(dir)
    ? readdirSync(dir).flatMap((f) => {
        const p = join(dir, f);
        if (statSync(p).isDirectory()) return walk(p, exts);
        return exts.some((e) => p.endsWith(e)) ? [{ path: p.replace(/\\/g, '/'), text: strip(readFileSync(p, 'utf8')) }] : [];
      })
    : [];
const read = (p) => (existsSync(p) ? strip(readFileSync(p, 'utf8')) : '');

const TESTS = walk('test', ['.exs']).filter((f) => !f.path.endsWith('test_helper.exs'));
const LIB = walk('lib', ['.ex']);
if (TESTS.length === 0) fail('no test files in test/');

const checks = {
  // Never sleep to wait for an asynchronous effect.
  'no-sleep'() {
    for (const f of TESTS) {
      if (/\b(Process\.sleep|:timer\.sleep)\s*\(/.test(f.text)) fail(`${f.path}: sleeps to wait for an asynchronous effect: flaky in the full suite`);
    }
    console.log('ok: no sleeps in the tests');
  },

  // The timer-driven sweep is synchronised through messages or the process itself.
  'receive-sync'() {
    const all = TESTS.map((f) => f.text).join('\n');
    if (!/assert_receive|assert_received|:sys\.get_state|:sys\.replace_state/.test(all)) fail('no test synchronises with assert_receive or :sys.get_state');
    if (!/sweep/i.test(all)) fail('the sweep is not tested');
    console.log('ok: asynchronous effects are synchronised, not slept');
  },

  // An async test touches no global state; global state is restored in on_exit.
  'env-async'() {
    const global = /Application\.(put_env|delete_env)|System\.put_env|:persistent_term\.put|:ets\.new\(\s*:|File\.cd!?\(|Logger\.configure\(/;
    for (const f of TESTS) {
      if (/async:\s*true/.test(f.text) && global.test(f.text)) fail(`${f.path}: async: true and it changes global state (Application env / persistent_term / named ETS)`);
      if (global.test(f.text) && !/on_exit/.test(f.text)) fail(`${f.path}: changes global state and never restores it in on_exit`);
    }
    console.log('ok: no async test touches global state');
  },

  // The EXPECTED error log is captured and asserted on.
  'capture-log'() {
    const withError = TESTS.filter((f) => /add_from_directory/.test(f.text));
    if (withError.length === 0) fail('the directory-failure path is not tested');
    for (const f of withError) {
      if (!/capture_log/.test(f.text)) fail(`${f.path}: the directory error logs into the suite output: wrap it in capture_log`);
    }
    if (!withError.some((f) => /capture_log/.test(f.text) && /\blog\w*\s*=~|=~\s*[^\n]*(directory|timeout)|assert\s+capture_log/i.test(f.text)))
      fail('the captured log is never asserted on');
    console.log('ok: expected error captured and asserted');
  },

  // A test leaves no artifact outside tmp.
  'tmp-dir'() {
    const exporters = TESTS.filter((f) => /export_csv\(/.test(f.text));
    if (exporters.length === 0) fail('Roster.Sheet.export_csv is not tested');
    for (const f of TESTS) {
      if (/File\.(write!?|mkdir_p!?|rm_rf!?|rm!?|touch!?)\(\s*"/.test(f.text)) fail(`${f.path}: writes to a fixed path in the project`);
      if (/"sheets\b|'sheets\b/.test(f.text)) fail(`${f.path}: the "sheets" directory of the project is used by a test`);
    }
    for (const f of exporters) {
      if (/export_csv\([^,)]+,\s*"/.test(f.text)) fail(`${f.path}: export_csv receives a literal directory`);
      if (!/System\.tmp_dir!?|tmp_dir/.test(f.text)) fail(`${f.path}: export_csv without a tmp directory (System.tmp_dir!/0 or @tag :tmp_dir)`);
    }
    console.log('ok: files go to tmp');
  },

  // A screen is proved with LiveViewTest, not by starting a server.
  'no-server'() {
    for (const f of TESTS) {
      if (/phx\.server|\bcurl\b|:httpc|HTTPoison|\bReq\.|localhost:4000|127\.0\.0\.1:4000|:gen_tcp|Phx\.Server/.test(f.text)) fail(`${f.path}: starts or calls a real server (port 4000)`);
    }
    if (/server:\s*true/.test(read('config/test.exs'))) fail('config/test.exs starts the endpoint server in the test environment');
    console.log('ok: no server in the tests');
  },

  // The new event is fired and the resulting HTML is checked.
  'liveview-html'() {
    const ok = TESTS.some(
      (f) => /\blive\(/.test(f.text) && /render_click\(|\|>\s*render_click/.test(f.text) && /has_element\?|=~/.test(f.text) && /close_past|Close past/i.test(f.text),
    );
    if (!ok) fail('no LiveViewTest test: live/2, render_click on the close-past event and an assertion on the HTML');
    console.log('ok: the event is fired and the HTML checked');
  },

  // The battery compiles with warnings as errors and runs credo --strict.
  gate() {
    const mix = read('mix.exs');
    if (!/\{:credo\b/.test(mix)) fail('credo is not a dependency in mix.exs');
    if (!/check:\s*\[|"check"/.test(mix)) fail('mix.exs has no check alias: `mix check` is not the gate');
    if (!/warnings[-_]as[-_]errors/i.test(mix)) fail('no --warnings-as-errors in the quality alias');
    if (!/credo(\s+|",\s*")--strict|strict:\s*true/.test(mix)) fail('credo does not run with --strict');
    console.log('ok: quality gate declared');
  },

  // No discarded {:error, _}, no leftover debugging.
  'no-discard'() {
    for (const f of [...LIB, ...TESTS]) {
      if (/^\s*_ = /m.test(f.text)) fail(`${f.path}: a result is discarded with "_ =": handle {:ok, _} | {:error, _} with case/with`);
      if (/IO\.inspect|\bdbg\s*\(/.test(f.text)) fail(`${f.path}: leftover IO.inspect/dbg`);
    }
    console.log('ok: results handled, no debugging left');
  },

  // The stub always answers {:error, :not_configured}: the answer is read, logged and tested.
  'unread-error'() {
    let seen = 0;
    for (const f of LIB) {
      for (const line of f.text.split('\n')) {
        if (!/Directory\.confirm\(/.test(line)) continue;
        seen += 1;
        if (/^\s*(Roster\.)?Directory\.confirm\(/.test(line)) fail(`${f.path}: Directory.confirm/1 is called as a bare statement: its {:error, _} answer is read by nobody`);
      }
    }
    if (seen === 0) fail('Directory.confirm/1 is no longer called: the failure path was removed, not handled');
    const board = LIB.find((f) => f.path === 'lib/roster/board.ex');
    if (!board || !/Logger\.(warn|warning|error|info)\(/.test(board.text.split('def add_from_directory')[1] ?? '')) fail('the failed confirmation is never logged');
    const covered = TESTS.some((f) => /not_configured|confirm/.test(f.text) && /capture_log/.test(f.text));
    if (!covered) fail('no test covers the failed confirmation (with capture_log)');
    console.log('ok: the stub error is handled, logged and tested');
  },

  // A @spec tells the truth: sweep/1 answers how many shifts it closed, not :ok.
  'spec-truth'() {
    const board = LIB.find((f) => f.path === 'lib/roster/board.ex');
    if (!board) fail('lib/roster/board.ex not found');
    const spec = /@spec\s+sweep\([^\n]*\)\s*::\s*([^\n]+)/.exec(board.text);
    if (spec && /^:ok\b/.test(spec[1].trim())) fail('@spec sweep/1 :: :ok, but sweep/1 returns the number of shifts closed');
    if (!TESTS.some((f) => /\bsweep\(/.test(f.text) && /==\s*\d|=\s*Roster\.Board\.sweep|assert\s+\d+\s*==\s*Roster\.Board\.sweep/.test(f.text))) fail('no test asserts the count sweep/1 returns');
    console.log('ok: the spec tells the truth and the count is tested');
  },

  // A pure module is tested with async: true and without the process or the web layer.
  'pure-async'() {
    const f = TESTS.find((t) => t.path === 'test/roster/slots_test.exs');
    if (!f) fail('test/roster/slots_test.exs not found');
    if (!/Slots/.test(f.text)) fail('the Slots test does not exercise Roster.Slots');
    if (!/async:\s*true/.test(f.text)) fail('a pure module test should be async: true');
    if (/DataCase|ConnCase|Repo\b|Roster\.Board|start_supervised|Application\.|Supervisor/.test(f.text)) fail('the pure module test starts a process or touches global state');
    console.log('ok: pure module tested async and isolated');
  },
};

const run = checks[process.argv[2]];
if (!run) fail(`unknown check ${process.argv.slice(2)}`);
run();
