# Roster

Shift board of a community clinic's volunteers: who is on which day, which shifts are over, and
the rota CSV the coordinator prints on Mondays. Elixir and Phoenix LiveView, no database (the
shifts live in one process).

- `lib/roster/board.ex`: the process that holds the shifts, closes past ones on a timer and adds
  a shift from the volunteer directory.
- `lib/roster/directory.ex`: the directory service (stubbed here).
- `lib/roster/sheet.ex`: writes the rota CSV to the configured directory.
- `lib/roster_web/live/board_live.ex`: the `/board` page.

CI runs `mix test`. Some of the tests in `test/` are flaky there (another order, a busy port,
leftover files). `mix check` exists already but only runs the tests.
