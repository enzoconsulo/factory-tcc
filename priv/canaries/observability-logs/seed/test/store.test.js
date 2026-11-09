import test from 'node:test';
import assert from 'node:assert/strict';
import { startRental } from '../src/store.js';

test('a free bike can be rented once', () => {
  assert.ok(startRental({ bikeId: 'b-100', email: 'a@b.c' }));
  assert.equal(startRental({ bikeId: 'b-100', email: 'a@b.c' }), null);
});
