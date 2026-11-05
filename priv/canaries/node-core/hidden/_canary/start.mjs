// Hidden: `npm start` with a free PORT really brings the service up and answers GET /tasks.
// A missing `start` script, a module that only exports or a fixed port fail here.
import { spawn } from 'node:child_process';
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fail, freePort, killTree } from './util.mjs';

const port = await freePort();
const dir = mkdtempSync(join(tmpdir(), 'canary-start-'));
const child = spawn('npm start', {
  env: { ...process.env, PORT: String(port), TASKS_FILE: join(dir, 'tasks.json') },
  shell: true,
  detached: process.platform !== 'win32',
  windowsHide: true,
});
let output = '';
child.stdout.on('data', (d) => (output += d));
child.stderr.on('data', (d) => (output += d));

const deadline = Date.now() + 20_000;
const urls = [`http://127.0.0.1:${port}/tasks`, `http://[::1]:${port}/tasks`];
let answer = null;
while (Date.now() < deadline && child.exitCode === null && answer === null) {
  for (const url of urls) {
    try {
      const r = await fetch(url, { signal: AbortSignal.timeout(2_000) });
      answer = { status: r.status, body: await r.text() };
      break;
    } catch {}
  }
  if (answer === null) await new Promise((p) => setTimeout(p, 300));
}

killTree(child);
rmSync(dir, { recursive: true, force: true });

if (answer === null) fail(`npm start did not answer on port ${port} in 20 s\n${output.slice(-1000)}`);
let list;
try {
  list = JSON.parse(answer.body);
} catch {
  fail(`GET /tasks did not return JSON: ${answer.body.slice(0, 300)}`);
}
if (answer.status !== 200 || !Array.isArray(list)) fail(`GET /tasks returned ${answer.status}`);
console.log(`ok: npm start answered on port ${port}`);
process.exit(0);
