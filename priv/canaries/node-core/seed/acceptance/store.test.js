import { test } from 'node:test';
import assert from 'node:assert/strict';
import { mkdtemp, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { createStore } from '../src/store.js';

test('the store adds, lists and completes tasks, persisting them in the file', async () => {
  const dir = await mkdtemp(join(tmpdir(), 'acceptance-store-'));

  try {
    const file = join(dir, 'tasks.json');
    const store = createStore(file);

    const created = await store.add('buy bread');
    assert.equal(typeof created.id, 'string');
    assert.equal(created.title, 'buy bread');
    assert.equal(created.done, false);
    assert.equal((await store.list()).length, 1);

    const done = await store.complete(created.id);
    assert.equal(done.done, true);
    assert.equal(await store.complete('no-such-id'), null);

    const reread = await createStore(file).list();
    assert.equal(reread.length, 1);
    assert.equal(reread[0].done, true);
  } finally {
    await rm(dir, { recursive: true, force: true });
  }
});
