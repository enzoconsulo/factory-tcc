# Gym

Member desk of a small gym: members, their check-ins at the front door, and the reports the
manager reads on the first of the month. Elixir, Ecto and PostgreSQL.

The production database is already live: about 4,000 members and a few hundred thousand
check-ins. Whatever is deployed has been migrated there, so the migrations in
`priv/repo/migrations/` are history.

- `lib/gym/member.ex`: the `members` table and its changeset (the desk's sign-up form).
- `lib/gym/checkin.ex`: one row per visit.
- `lib/gym/members.ex`: reads and writes for the desk.
- `lib/gym/reports.ex`: the manager's reports.

Run it with `mix ecto.setup` (not available in this environment) and `mix test`.
