import test from 'node:test';
import assert from 'node:assert/strict';
import { lockerFor } from '../src/index.js';

test('a heavy parcel gets a large locker near its zip code', () => {
  assert.deepEqual(lockerFor({ zip: '90210', weightKg: 12 }), { locker: 'L-902', size: 'L' });
});
