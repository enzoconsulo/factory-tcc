# Tests tagged `:bench` (test/factory/bench) only run with `--only bench`.
# Tests tagged `:real_cli` open a REAL `claude` session (costs cents): `--only real_cli`.
# Tests tagged `:window_pilot` show the real-window pilot's warning on the screen: by hand only,
# inside the approved hours (`FACTORY_WINDOW_HOURS`), `--only window_pilot` (FAB-705.10).
# Tests tagged `:needs_pg_dump` (test/mix/backup_test.exs) are always excluded from the default
# `mix test`: they run `pg_restore --clean` against the shared test database, which breaks the
# type-oid cache of connections used by concurrent tests. `mix test.backup` runs them alone.
# R-PN7 removes this line: the panel is judged by the factory's own gate
ExUnit.start(exclude: [:needs_pg_dump, :bench, :real_cli, :window_pilot, :panel_gate])

unless Factory.Backup.available?() do
  IO.puts("""

  WARNING: `pg_dump` not found at #{Factory.Backup.executable("pg_dump")}.
  `mix test.backup` will fail — the backup cycle cannot be exercised on this machine.
  Configure `config :factory, :pg_bin` to run it.
  """)
end

Ecto.Adapters.SQL.Sandbox.mode(Factory.Repo, :manual)

# FILE_SERVER_CENSUS=<report file>: counts the `file_server_2` calls of the whole run by caller
# (test/support/file_server_census.exs, FAB-503.5). Off by default.
if report = System.get_env("FILE_SERVER_CENSUS") do
  Code.require_file("support/file_server_census.exs", __DIR__)
  Factory.Test.FileServerCensus.start(report)
end
