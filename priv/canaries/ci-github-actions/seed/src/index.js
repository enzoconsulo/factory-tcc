export function lockerFor(parcel) {
  return { locker: `L-${String(parcel.zip).slice(0, 3)}`, size: parcel.weightKg > 10 ? 'L' : 'S' };
}
