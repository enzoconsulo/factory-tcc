import Config

config :roster, RosterWeb.Endpoint,
  adapter: Bandit.PhoenixAdapter,
  http: [port: 4000],
  secret_key_base: String.duplicate("roster-dev-secret-", 4),
  live_view: [signing_salt: "roster-salt"]

config :roster, sweep_every: 60_000, sheet_dir: "sheets"

import_config "#{config_env()}.exs"
