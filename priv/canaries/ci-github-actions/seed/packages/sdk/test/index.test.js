import test from 'node:test';
import assert from 'node:assert/strict';
import { bookingRequest } from '../src/index.js';

test('a booking goes to the shop and carries the parcel and size', () => {
  assert.deepEqual(bookingRequest({ shopId: 's-1', parcelId: 'p-9' }), { path: '/shops/s-1/bookings', body: { parcelId: 'p-9', size: 'S' } });
});
