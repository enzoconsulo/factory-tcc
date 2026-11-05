// Hidden: the REST routes of `createServer(store)` - create, list, complete, 400 and 404.
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
import { fail } from './util.mjs';

const guard = setTimeout(() => fail('the routes did not answer in 20 s'), 20_000);
const { createStore } = await import(pathToFileURL(resolve('src/store.js')).href);
const { createServer } = await import(pathToFileURL(resolve('src/server.js')).href);

const dir = mkdtempSync(join(tmpdir(), 'canary-routes-'));
const server = createServer(createStore(join(dir, 'tasks.json')));
await new Promise((ok) => server.listen(0, '127.0.0.1', ok));
const base = `http://127.0.0.1:${server.address().port}`;

async function call(method, path, body) {
  const r = await fetch(base + path, {
    method,
    headers: body === undefined ? {} : { 'content-type': 'application/json' },
    body: body === undefined ? undefined : JSON.stringify(body),
    signal: AbortSignal.timeout(5_000),
  });
  const text = await r.text();
  let json = null;
  try {
    json = JSON.parse(text);
  } catch {}
  return { status: r.status, json, text };
}

const expect = (ok, message, r) => ok || fail(`${message} (got ${r.status} ${r.text.slice(0, 200)})`);

try {
  let r = await call('GET', '/tasks');
  expect(r.status === 200 && Array.isArray(r.json) && r.json.length === 0, 'empty GET /tasks should be 200 []', r);

  r = await call('POST', '/tasks', { title: 'water plants' });
  expect(r.status === 201 && r.json?.title === 'water plants' && r.json?.done === false, 'POST /tasks should be 201 with the task', r);
  const id = r.json.id;

  r = await call('POST', '/tasks', {});
  expect(r.status === 400, 'POST /tasks without title should be 400', r);

  r = await call('POST', `/tasks/${encodeURIComponent(id)}/complete`);
  expect(r.status === 200 && r.json?.done === true, 'complete should be 200 with done=true', r);

  r = await call('POST', '/tasks/no-such-id/complete');
  expect(r.status === 404, 'complete with unknown id should be 404', r);

  r = await call('GET', '/no-such-route');
  expect(r.status === 404, 'unknown route should be 404', r);

  r = await call('GET', '/tasks');
  expect(r.status === 200 && r.json?.length === 1 && r.json[0].done === true, 'GET /tasks should list the completed task', r);
} finally {
  await Promise.race([
    new Promise((ok) => {
      server.close(ok);
      server.closeAllConnections?.();
    }),
    new Promise((ok) => setTimeout(ok, 3_000)),
  ]);
  rmSync(dir, { recursive: true, force: true });
}

clearTimeout(guard);
console.log('ok: routes create, list, complete, 400 and 404');
process.exitCode = 0;
setTimeout(() => process.exit(0), 2_000).unref();
