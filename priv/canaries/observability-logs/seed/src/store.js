import { randomUUID } from 'node:crypto';

export const bikes = new Map([
  ['b-100', { id: 'b-100', model: 'city', free: true }],
  ['b-200', { id: 'b-200', model: 'cargo', free: true }],
]);
export const rentals = new Map();

export function startRental({ bikeId, email }) {
  const bike = bikes.get(bikeId);
  if (!bike || !bike.free) return null;
  bike.free = false;
  const rental = { id: randomUUID(), bikeId, customerId: `c-${email.length}${bikeId.length}`, email, startedAt: new Date().toISOString() };
  rentals.set(rental.id, rental);
  return rental;
}
