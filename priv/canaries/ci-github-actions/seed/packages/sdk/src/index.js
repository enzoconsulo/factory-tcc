// The client that partner shops use to book a locker slot.
export function bookingRequest({ shopId, parcelId, size = 'S' }) {
  return { path: `/shops/${shopId}/bookings`, body: { parcelId, size } };
}
