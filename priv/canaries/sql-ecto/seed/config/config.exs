import Config

config :gym, ecto_repos: [Gym.Repo]

config :gym, Gym.Repo,
  database: "gym_dev",
  username: "postgres",
  password: "postgres",
  hostname: "localhost"

if config_env() == :test do
  config :gym, Gym.Repo,
    database: "gym_test",
    pool: Ecto.Adapters.SQL.Sandbox
end
