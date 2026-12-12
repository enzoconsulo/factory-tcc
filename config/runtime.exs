import Config

# config/runtime.exs is executed for all environments, including
# during releases. It is executed after compilation and before the
# system starts, so it is typically used to load production configuration
# and secrets from environment variables or elsewhere. Do not define
# any compile-time configuration in here, as it won't be applied.
# The block below contains prod specific runtime configuration.

# ## Using releases
#
# If you use `mix release`, you need to explicitly enable the server
# by passing the PHX_SERVER=true when you start it:
#
#     PHX_SERVER=true bin/factory start
#
# Alternatively, you can use `mix phx.gen.release` to generate a `bin/server`
# script that automatically sets the env var above.
if System.get_env("PHX_SERVER") do
  config :factory, FactoryWeb.Endpoint, server: true
end

config :factory, FactoryWeb.Endpoint,
  http: [port: String.to_integer(System.get_env("PORT", "4000"))]

# The default provider is the fake one (test suite and dev, no spend); the real CLI is
# switched on through the environment.
if System.get_env("FACTORY_PROVIDER") == "claude_cli" do
  config :factory, :provider, Factory.Provider.ClaudeCLI
end

# The directory the Claude CLI keeps its session files in (`CLAUDE_CONFIG_DIR`, else `~/.claude`):
# `Factory.Provider.ClaudeCLI` lets the model read what the CLI saved under it (tool-results).
# Read here, not in `lib/`: the network adapter is the only module that reads the environment.
config :factory,
       :claude_config_dir,
       System.get_env("CLAUDE_CONFIG_DIR") || Path.join(System.user_home!(), ".claude")

# The builder cap. `config.exs` sets `:auto` (derived from the machine by `Factory.Capacity` at
# boot); `FACTORY_MAX_BUILDERS` (1 to 16) overrides
# the scheduler/exclusion limit AND the Oban `builder` and `reviewer` queues, which have to move
# together (the 8 GB profile runs with 2; a reviewer queue narrower than the builders that feed
# it is the bottleneck). An invalid value is ignored, with a warning.
with value when is_binary(value) <- System.get_env("FACTORY_MAX_BUILDERS") do
  case Integer.parse(value) do
    {builders, ""} when builders in 1..16 ->
      config :factory, :max_builders, builders

      # Config deep-merges keyword lists, so only these two change in the other queues' list.
      config :factory, Oban, queues: [builder: builders, reviewer: builders]

    _invalid ->
      IO.warn("FACTORY_MAX_BUILDERS=#{inspect(value)} ignored: expected an integer from 1 to 16")
  end
end

# The free photo bank of the conception (FAB-407.34, `Factory.Photos`): Pexels with this key,
# Openverse (no key) without it. Never read in the test suite.
if config_env() != :test do
  config :factory, :pexels_key, System.get_env("PEXELS_API_KEY")
end

# The isolation. `config.exs` sets `:worktree` (each task in its own tree);
# `FACTORY_ISOLATION=shared` picks the reserve, the single shared tree, for this boot, with no
# versioned file edited. `worktree` names the default in full. Any other value is ignored, with a
# warning.
with value when is_binary(value) <- System.get_env("FACTORY_ISOLATION") do
  case value do
    "shared" ->
      config :factory, :isolation, :shared

    "worktree" ->
      config :factory, :isolation, :worktree

    _invalid ->
      IO.warn("FACTORY_ISOLATION=#{inspect(value)} ignored: expected shared or worktree")
  end
end

# `FACTORY_QUIET=1` (FAB-505.2): the mode of the command-line tasks (`Factory.Quiet`) for
# `mix run` and `iex -S mix`. No boot recovery (no orphaned job given back, no task given a job,
# no autopilot restarted, no sweep) and Oban with no queue and no plugin: a job inserted here
# stays `available` for a running factory. `false` replaces the lists (`[]` would deep-merge into
# them and keep them). Last of the Oban settings, so it also wins over `FACTORY_MAX_BUILDERS`.
# Without the variable a server boots as before. Not in `:test` (R-CI21): an exported variable
# must not change what `mix test` reads; a quiet test sets `:quiet` in the application config.
if config_env() != :test and System.get_env("FACTORY_QUIET") == "1" do
  config :factory, :quiet, true
  config :factory, :boot_recovery, false
  config :factory, Oban, queues: false, plugins: false
end

# `FACTORY_NO_RELOAD=1` (see `dev.exs`): no request goes through `Phoenix.CodeReloader`
# (`FactoryWeb.CodeReloaderSwitch` reads `:reload_requests` on every request), and no live reload
# either. Both are runtime, so alternating the variable needs no recompile.
if config_env() == :dev and System.get_env("FACTORY_NO_RELOAD") == "1" do
  config :factory, :reload_requests, false
end

if config_env() == :dev and System.get_env("FACTORY_NO_RELOAD") != "1" do
  # Reload browser tabs when matching files change.
  config :factory, FactoryWeb.Endpoint,
    live_reload: [
      web_console_logger: true,
      patterns: [
        # Static assets, except user uploads
        ~r"priv/static/(?!uploads/).*\.(js|css|png|jpeg|jpg|gif|svg)$"E,
        # Router, Controllers, LiveViews and LiveComponents
        ~r"lib/factory_web/router\.ex$"E,
        ~r"lib/factory_web/(controllers|live|components)/.*\.(ex|heex)$"E
      ]
    ]
end

if config_env() == :prod do
  database_url =
    System.get_env("DATABASE_URL") ||
      raise """
      environment variable DATABASE_URL is missing.
      For example: ecto://USER:PASS@HOST/DATABASE
      """

  maybe_ipv6 = if System.get_env("ECTO_IPV6") in ~w(true 1), do: [:inet6], else: []

  config :factory, Factory.Repo,
    # ssl: true,
    url: database_url,
    pool_size: String.to_integer(System.get_env("POOL_SIZE") || "10"),
    # For machines with several cores, consider starting multiple pools of `pool_size`
    # pool_count: 4,
    socket_options: maybe_ipv6

  # The secret key base is used to sign/encrypt cookies and other secrets.
  # A default value is used in config/dev.exs and config/test.exs but you
  # want to use a different value for prod and you most likely don't want
  # to check this value into version control, so we use an environment
  # variable instead.
  secret_key_base =
    System.get_env("SECRET_KEY_BASE") ||
      raise """
      environment variable SECRET_KEY_BASE is missing.
      You can generate one by calling: mix phx.gen.secret
      """

  host = System.get_env("PHX_HOST") || "example.com"

  config :factory, :dns_cluster_query, System.get_env("DNS_CLUSTER_QUERY")

  config :factory, FactoryWeb.Endpoint,
    url: [host: host, port: 443, scheme: "https"],
    http: [
      # Enable IPv6 and bind on all interfaces.
      # Set it to  {0, 0, 0, 0, 0, 0, 0, 1} for local network only access.
      # See the documentation on https://bandit.hexdocs.pm/Bandit.html#t:options/0
      # for details about using IPv6 vs IPv4 and loopback vs public addresses.
      ip: {0, 0, 0, 0, 0, 0, 0, 0}
    ],
    secret_key_base: secret_key_base

  # ## SSL Support
  #
  # To get SSL working, you will need to add the `https` key
  # to your endpoint configuration:
  #
  #     config :factory, FactoryWeb.Endpoint,
  #       https: [
  #         ...,
  #         port: 443,
  #         cipher_suite: :strong,
  #         keyfile: System.get_env("SOME_APP_SSL_KEY_PATH"),
  #         certfile: System.get_env("SOME_APP_SSL_CERT_PATH")
  #       ]
  #
  # The `cipher_suite` is set to `:strong` to support only the
  # latest and more secure SSL ciphers. This means old browsers
  # and clients may not be supported. You can set it to
  # `:compatible` for wider support.
  #
  # `:keyfile` and `:certfile` expect an absolute path to the key
  # and cert in disk or a relative path inside priv, for example
  # "priv/ssl/server.key". For all supported SSL configuration
  # options, see https://plug.hexdocs.pm/Plug.SSL.html#configure/1
  #
  # We also recommend setting `force_ssl` in your config/prod.exs,
  # ensuring no data is ever sent via http, always redirecting to https:
  #
  #     config :factory, FactoryWeb.Endpoint,
  #       force_ssl: [hsts: true]
  #
  # Check `Plug.SSL` for all available options in `force_ssl`.
end

# The folder of the reference images of the craft judge (not versioned); see `Factory.Design.References`.
with dir when is_binary(dir) <- System.get_env("DESIGN_REFERENCES_DIR") do
  config :factory, :design_references, dir: dir
end
