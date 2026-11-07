import Config

config :pantry, PantryWeb.Endpoint,
  adapter: Bandit.PhoenixAdapter,
  http: [port: 4000],
  secret_key_base: String.duplicate("pantry-dev-secret-", 4),
  live_view: [signing_salt: "pantry-salt"]

config :pantry, sweep_every: 60_000, report_dir: "reports"

import_config "#{config_env()}.exs"
