import assert from 'node:assert/strict';
import { test } from 'node:test';
import { parseArgs } from '../src/cli.js';

test('parseArgs separates words from flags', () => {
  const { pos, flags } = parseArgs(['plant', 'add', 'Sage', '--qty', '3', '--json']);
  assert.deepEqual(pos, ['plant', 'add', 'Sage']);
  assert.deepEqual(flags, { qty: '3', json: true });
});
