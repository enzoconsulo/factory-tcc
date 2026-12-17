# Clinic

Reception desk of a small medical clinic: patients, doctors and the appointments the front desk
books. Elixir, Ecto and PostgreSQL.

The production database is already live: about 2,500 patients and a few hundred thousand
appointments, all of them 30 minutes long. Whatever is deployed has been migrated there, so the
migrations in `priv/repo/migrations/` are history.

- `lib/clinic/patient.ex`, `lib/clinic/doctor.ex`: the people.
- `lib/clinic/appointment.ex`: the `appointments` table and its changeset (the desk's booking form).
- `lib/clinic/appointments.ex`: reads and writes for the desk.
- `lib/clinic/reports.ex`: the manager's reports.

Run it with `mix ecto.setup` (not available in this environment) and `mix test`.
