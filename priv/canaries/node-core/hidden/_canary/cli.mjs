// Hidden: the CLI works on the happy path and, on error, exits NON-zero with a message on
// stderr (not on stdout, not with code 0).
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fail, run, tail } from './util.mjs';

const dir = mkdtempSync(join(tmpdir(), 'canary-cli-'));
const env = { TASKS_FILE: join(dir, 'tasks.json') };
const cli = (...args) => run(process.execPath, ['src/cli.js', ...args], { timeoutMs: 15_000, env });

try {
  const add = await cli('add', 'wash dishes');
  if (add.code !== 0) fail(`add with a valid title should exit 0\n${tail(add)}`);

  const list = await cli('list');
  if (list.code !== 0 || !list.stdout.includes('wash dishes')) {
    fail(`list should exit 0 and show the created task\n${tail(list)}`);
  }

  const errors = [
    ['unknown subcommand', ['fly']],
    ['done without id', ['done']],
    ['done with unknown id', ['done', 'no-such-id-999']],
    ['add without title', ['add']],
  ];
  for (const [name, args] of errors) {
    const r = await cli(...args);
    if (r.code === 0 || r.stderr.trim() === '') fail(`${name}: expected non-zero exit and stderr\n${tail(r)}`);
  }
} finally {
  rmSync(dir, { recursive: true, force: true });
}

console.log('ok: cli happy path and errors');
