import Config

# Configure your database
#
# The MIX_TEST_PARTITION environment variable can be used
# to provide built-in test partitioning in CI environment.
# Run `mix help test` for more information.
# 127.0.0.1 rather than "localhost": the cluster listens on IPv4 only, so this skips a name
# lookup and an IPv6 attempt that always fails first. Authentication is `trust`; the password
# is ignored.
config :factory, Factory.Repo,
  username: "postgres",
  password: "postgres",
  hostname: "127.0.0.1",
  port: 5432,
  database: "factory_test#{System.get_env("MIX_TEST_PARTITION")}",
  pool: Ecto.Adapters.SQL.Sandbox,
  pool_size: System.schedulers_online() * 2

# `testing: :manual` disables queues, peer and plugins of the global Oban instance, so no
# ordinary test runs background work by accident. Tests that need real processing start their
# own named instance (see `test/factory/queue/worker_test.exs`).
config :factory, Oban, testing: :manual

# We don't run a server during test. If one is required,
# you can enable the server option below.
config :factory, FactoryWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}, port: 4002],
  secret_key_base: "7KeJJIn0td4+fRlWULIY1+t2BVIdrcymaziDuY6z7p14Vei65brRmaxzW6tR9j6N",
  server: false

# Print only warnings and errors during test
config :logger, level: :warning

# Initialize plugs at runtime for faster test compilation
config :phoenix, :plug_init_mode, :runtime

# Enable helpful, but potentially expensive runtime checks
config :phoenix_live_view,
  enable_expensive_runtime_checks: true

# Sort query params output of verified routes for robust url comparisons
config :phoenix,
  sort_verified_routes_query_params: true

# Every Req request in the test suite goes to `Factory.NoNetwork`, a Plug that raises: a request
# reaching it is one a test forgot to stub. A config-level Plug is used instead of
# `Req.Test.stub/2` because stubs are per process and the suite runs `async: true`.
# The E2 milestone test relies on this guarantee.
config :req, default_options: [plug: Factory.NoNetwork]

# The usage script (FAB-705.8) is off in the suite: the older phase-plan fixtures have no usage
# task; the tests that cover it turn it on (or read the defaults).
config :factory, :simulated_users, %{script: false, enabled: false, window_hours: []}

# The catalog levers (FAB-707.23) are off in the suite: the tests that cover them pass
# `levers:` explicitly, and the rest keeps asserting the index as it was.
config :factory, :catalog_levers, []

# The suite pins the builder cap, so no test depends on the RAM of the machine running it; the
# `:auto` path is covered by `test/factory/capacity_test.exs`.
config :factory, :max_builders, 3

# Nor on its free memory: the autopilot's memory reducer (FAB-503.4) is covered by passing
# `free_memory:` to `Factory.Autopilot.Server`.
config :factory, :autopilot_free_memory, :unknown

# Nor on the machine's: the gate of heavy commands and the walls of a session cut with the
# memory below the floor (`Factory.Capacity.machine_free_mb/1`, FAB-503.7) are covered with
# `free_memory:` or by setting this key inside the test.
config :factory, :machine_free_memory, :unknown

# Nor on its PATH: no criterion program counts as missing (`Factory.Criteria.Allowlist.absent/0`,
# FAB-407.10); the tests that cover a missing one set this key.
config :factory, :absent_programs, []

# The boot recovery (`Factory.Boot`) touches the queue and the autopilot files of the whole
# database; the suite turns it off and the tests call `Factory.Boot.run/1` on purpose.
config :factory, :boot_recovery, false

# The suite runs in the reserve, the single shared tree: most of its projects are a bare directory
# with no repository, and a task's own worktree needs one. The tests of the default name it, with
# `isolation: :worktree` or `Application.put_env/3`; `test/factory/isolation_default_test.exs`
# covers the dispatch that names nothing.
config :factory, :isolation, :shared

# The verification lot (`Factory.Queue.Integration`) is off in the suite: the tests of the plain
# worktree verifier keep asserting it as it was, and the ones that cover the lot (and the
# milestone) turn it on with `verify_batch:` or `Application.put_env/3`.
config :factory, :verify_batch, 1

# The scripted fake answers in arrival order, so the suite researches one front at a time;
# the tests of the parallel step B ask for more through the `:research_concurrency` option.
config :factory, :research_concurrency, 1

# The second judge of the milestone review (FAB-705.14) is off in tests; its own tests turn it on.
config :factory, :milestone_review, %{model: "opus-5", enabled: true, second_model: nil}

# The polish of the final screen (FAB-407.31) and the sketches of the screens (FAB-407.32) are paid
# calls after the refine, so the scripted answers of the older tests would run out; their own
# tests turn them on with the options `polish: true` and `screens: true`.
config :factory, :conception, %{polish: false, screens: false, photos: false}

# The craft judge (FAB-705.16) is a paid call after the scripted ones: off here, its tests turn it on.
config :factory, :craft_judge, %{model: "opus-5", enabled: false}
