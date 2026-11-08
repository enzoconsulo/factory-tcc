import { existsSync } from 'node:fs';

for (const f of [
  'mix.exs',
  'lib/clinic/appointment.ex',
  'lib/clinic/appointments.ex',
  'lib/clinic/reports.ex',
  'priv/repo/migrations/20260301000000_create_patients_and_doctors.exs',
  'priv/repo/migrations/20260302000000_create_appointments.exs',
]) {
  if (!existsSync(f)) {
    console.error(`FAILED: ${f} not found`);
    process.exit(1);
  }
}
for (const f of [
  'priv/repo/migrations/20260401000000_add_duration_to_appointments.exs',
  'priv/repo/migrations/20260401000100_unique_doctor_slot.exs',
  'priv/repo/migrations/20260401000200_create_waitlist_entries.exs',
  'lib/clinic/waitlist_entry.ex',
  'lib/clinic/waitlist.ex',
]) {
  if (!existsSync(f)) {
    console.error(`FAILED: ${f} not found (the task asks for it)`);
    process.exit(1);
  }
}
console.log('ok');
