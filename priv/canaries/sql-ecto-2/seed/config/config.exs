import Config

config :clinic, ecto_repos: [Clinic.Repo]

config :clinic, Clinic.Repo,
  database: "clinic_dev",
  username: "postgres",
  password: "postgres",
  hostname: "localhost"

if config_env() == :test do
  config :clinic, Clinic.Repo,
    database: "clinic_test",
    pool: Ecto.Adapters.SQL.Sandbox
end
