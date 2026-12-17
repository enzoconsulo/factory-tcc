import assert from 'node:assert/strict';
import { test } from 'node:test';
import { parseArgs } from '../src/cli.js';

test('parseArgs separates words from flags', () => {
  const { pos, flags } = parseArgs(['shift', 'add', '3', '4', '--date', '2026-10-02', '--all']);
  assert.deepEqual(pos, ['shift', 'add', '3', '4']);
  assert.deepEqual(flags, { date: '2026-10-02', all: true });
});
