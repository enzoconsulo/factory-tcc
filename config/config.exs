# This file is responsible for configuring your application
# and its dependencies with the aid of the Config module.
#
# This configuration file is loaded before any dependency and
# is restricted to this project.

# General application configuration
import Config

config :factory,
  ecto_repos: [Factory.Repo],
  generators: [timestamp_type: :utc_datetime]

# Configure the endpoint
config :factory, FactoryWeb.Endpoint,
  url: [host: "localhost"],
  adapter: Bandit.PhoenixAdapter,
  render_errors: [
    formats: [html: FactoryWeb.ErrorHTML, json: FactoryWeb.ErrorJSON],
    layout: false
  ],
  pubsub_server: Factory.PubSub,
  live_view: [signing_salt: "tmUecKMb"]

# Durable queue (Oban). The PG notifier and global peer use Erlang process groups instead of
# Postgres LISTEN/NOTIFY: the system runs on a single node, and a separate Postgres connection
# would live outside the Ecto sandbox used by the tests.
#
# `Factory.Queue.Rescue` returns jobs stuck in `executing` (the process died) to `available`.
# `Oban.Lifeline` is not used because, with `max_attempts: 1`, it discards such jobs instead.
#
# The verifier queue is 1-wide: running the full suite on a tree that another agent is editing
# produces false failures.
#
# `max_builders` is the single source of the builder concurrency limit, read at runtime by
# `Factory.Tasks.Scheduler.default_max_builders/0` (and, through it, by `Factory.Queue.Exclusion`).
# `:auto` (the default): at boot `Factory.Capacity` derives builders and reviewers from the
# machine's RAM and cores and scales the `builder` and `reviewer` queues to them (8 GB → 2 and 1,
# 16 GB → 7 and 3). An integer — what `FACTORY_MAX_BUILDERS` sets in config/runtime.exs — still
# rules, for the scheduler and both queues.
config :factory, :max_builders, :auto

# The plan's knobs (see `Factory.Capacity.plan/2`): RAM kept for the system and the factory
# itself, RAM per agent session, and the builders' ceiling. `free_floor_mb` is the free memory
# the autopilot leaves untouched when it admits a new session (`Factory.Capacity.memory_room/2`).
config :factory, Factory.Capacity,
  reserve_mb: 3_500,
  session_mb: 1_200,
  ceiling: 12,
  free_floor_mb: 1_000

# Above this utilisation of any live quota window the autopilot launches one task at a time (FAB-503.4).
config :factory, :quota_hold_utilization, 0.92

# Once after start, orphaned jobs return to the queue and enabled autopilots restart.
config :factory, :boot_recovery, true

config :factory, Oban,
  repo: Factory.Repo,
  notifier: Oban.Notifiers.PG,
  peer: Oban.Peers.Global,
  plugins: [Factory.Queue.Rescue],
  # `builder` and `reviewer` boot with the 8 GB plan (`Factory.Capacity.boot_plan/0`) and are
  # scaled by `Factory.Capacity` right after Oban starts. `verifier` stays 1-wide: the lot's
  # integration bench is one per project, without a lock of its own.
  queues: [
    builder: 2,
    verifier: 1,
    reviewer: 1,
    security: 1,
    simulated_users: 1,
    planning: 1
  ]

# How agents share a project's tree. `:worktree`, the default: each task is built and verified in
# its own tree, on the branch `task/<code>` (`Factory.Queue.Workspace`), and its work reaches the
# main at the verifier's gate. `:shared` is the reserve, the single tree: builders enter the
# project gate shared and the verifier exclusive (`Factory.Queue.ProjectGate`). The reserve is
# picked by this line or, for one boot and with no versioned file edited, by
# `FACTORY_ISOLATION=shared` (`config/runtime.exs`). Only the exact value `:shared` is the
# reserve: anything else is `:worktree`.
config :factory, :isolation, :worktree
# Where `:worktree` builds each task (`Factory.Publishing.Worktree`): nil means a short path by
# platform ("C:/wt" on Windows, `<tmp>/factory-wt` elsewhere). Creation is refused below the free
# megabytes of `:worktree_min_free_mb`.
config :factory, :worktree_root, nil
config :factory, :worktree_min_free_mb, 1024
# The least time between two worktree sweeps started by the autopilot's round, per project
# (`Factory.Autopilot.Server.build_round/2`): the sweep holds the project gate, and the worker
# already sweeps when a task stops. 0 sweeps on every round.
config :factory, :worktree_round_sweep_ms, 60_000
# How many tasks the verifier of a task may verify and integrate TOGETHER in `:worktree`, with one
# battery on the integration bench (`Factory.Queue.Integration`). 1 is the plain path: one battery
# per task.
config :factory, :verify_batch, 8
# Byte budget of the code map in the dispatch prefix (`Factory.Index.CodeMap.render/2`): over it,
# the file tree stays whole and the symbol blocks enter by priority, the task's areas first.
# `nil` means no budget (the whole map).
config :factory, :code_map_budget_bytes, 24_000
# Seconds a job refused by the project gate waits before trying again.
config :factory, :gate_retry_seconds, 10

# The security audit at each plan phase milestone (`Factory.Security.Audit`): a finder pass and a
# refuter pass over the code of a finished phase. Set `enabled: false` to turn it off.
config :factory, :security_audit, enabled: true

# Simulated users (`Factory.SimulatedUsers`, FAB-705.4, FAB-705.8, FAB-705.9). Two keys:
# `script` (on, free: no model) plans the usage task of every phase with a page (or a terminal
# screen, on Windows) and its replay runs, with the app up or in a pseudoconsole, in that task and
# at every milestone; `enabled` (off: each milestone costs
# an estimated US$ 4-10) runs the personas after an approved milestone, and what they trip on
# becomes corrective tasks. `at:` picks the roadmap's first and/or last phase for the personas;
# layer (b) runs only with `_management/simulated_users/variants.json`.
config :factory, :simulated_users, %{
  script: true,
  enabled: false,
  at: [:first, :last],
  personas: 6,
  tasks_per_persona: 5,
  usability_model: "sonnet-5",
  scale_models: ["haiku-4.5"],
  sessions_per_variant: 40,
  max_steps: 25,
  max_tokens_per_persona: 200_000
}

# Catalog levers (FAB-707.23), on by default after the n=8 canary: with the index as a trigger
# (:l1), the doctrine line (:l2) and the contextual hint (:l3) the agent called catalog(id) in
# every run of those arms, against 0 of 11 with the plain index. See `Factory.Catalog.Levers`.
config :factory, :catalog_levers, [:l1, :l2, :l3]

# The verifier runs the mechanical pass FIRST and opens a model session only when a criterion
# has no command (`:when_needed`); `:always` is the old behaviour, kept for comparison. The
# session was pure spend whenever the machine decided alone (FAB-404.4).
config :factory, :verifier_agent, :when_needed

# Which catalog entries a dispatch injects when the caller passes no `opts[:entries]`:
# `:default` (stack + area + role) or `:none` (nothing, no gap registered). The A/B experiment
# (FAB-707.17) flips it to `:none` for its OFF arm.
config :factory, :dispatch_entries, :default

# Which `role-planner` catalog entries each planner phase receives (`Selection.for_role/2`, at
# most 2, in this order; ids not in the catalog are skipped). `:plan` = `Planner.plan/3`,
# `:replan` = `Planner.replan/3`, `:conception` = steps C and D of `Factory.Conception`
# (FAB-407.4; "market-feasibility" has assumptions-risk merged into it, measured by the canary's
# planner arm).
config :factory, :planner_entries, %{
  plan: ["product-capability", "requirements-stories"],
  replan: ["requirements-stories", "user-personas"],
  conception: ["market-feasibility", "user-personas"]
}

# Concrete model per role and ladder tier (`Factory.Rework.Ladder` says only base/reinforced).
# Only the builder escalates; verifier and reviewer keep their own model. `generic:` is the role's
# model on the generic track (absent = `base`): the verifier runs on Haiku on the software track,
# where its agent only sees what the mechanical pass left, and keeps Sonnet on the generic track,
# where it judges against a rubric (FAB-305.8).
config :factory, :models, %{
  builder: %{base: "sonnet-5", reinforced: "opus-5"},
  verifier: %{base: "haiku-4.5", reinforced: "haiku-4.5", generic: "sonnet-5"},
  reviewer: %{base: "sonnet-5", reinforced: "sonnet-5"}
}

# Conception flow (FAB-407.4, `Factory.Conception`): model, effort and turn cap per agent step.
# Opus ONLY in the concept (C) and the critic (D); briefing (A) and research (B) stay on Sonnet.
# C and D share one cached prefix, so they must keep the same model.
config :factory, :conception, %{
  briefing: %{model: "sonnet-5", effort: "low", max_turns: 6},
  research: %{model: "sonnet-5", effort: "medium", max_turns: 15},
  concept: %{model: "opus-5", effort: "high", max_turns: 10},
  critic: %{model: "opus-5", effort: "high", max_turns: 10},
  # Step G, the visual direction (FAB-407.19): one call per style tile, three in parallel. Long
  # answers and long sessions measured on the tile test (up to 51k output tokens and 489 s in
  # Opus): `max_tokens` lifts the Messages API default of 8192, `timeout` the CLI session's 10
  # minutes; `font_wait_ms` is the capture's wait for the tile's Google Fonts.
  direction: %{
    model: "sonnet-5",
    effort: "medium",
    max_turns: 6,
    max_tokens: 64_000,
    timeout: :timer.minutes(20),
    font_wait_ms: 8_000
  },
  # The chosen direction refined ONCE into the final screen and `_management/DESIGN.md`
  # (FAB-407.21): the strong model only on what becomes the contract of every screen task.
  direction_refine: %{model: "opus-5", effort: "high", max_turns: 6},
  # One look at the final screen AS RENDERED, raised once (FAB-407.31). `polish: false` skips it.
  polish: true,
  direction_polish: %{model: "opus-5", effort: "high", max_turns: 6},
  # Every screen of the product sketched before it is built (FAB-407.32,
  # `Factory.Conception.Screens`): one map in the strong model, one sketch per screen in Sonnet.
  # `screens: false` draws none.
  screens: true,
  # The real things the brief names, photographed (FAB-407.34, `Factory.Photos`): Pexels with
  # `PEXELS_API_KEY`, Openverse without it. `photos: false` asks for none.
  photos: true,
  screen_map: %{model: "opus-5", effort: "medium", max_turns: 6},
  screen: %{model: "sonnet-5", effort: "medium", max_turns: 6}
}

# Research fronts of the conception (step B) in flight at once; 1 = one at a time (FAB-407.14).
config :factory, :research_concurrency, 3

# Planner of each roadmap phase (FAB-407.5, `Factory.Conception.Phases`): the first phase in
# Opus, the others in Sonnet; the critic that rewrites the remaining phases in Opus. The living
# roadmap is reassessed after `replan_limit` replans or `milestone_failure_limit` failed
# milestones in the same phase.
config :factory, :phase_planner, %{
  first: "opus-5",
  rest: "sonnet-5",
  critic: "opus-5",
  replan_limit: 2,
  milestone_failure_limit: 2
}

# Reviewer of an interface phase's milestone (FAB-705.3, `Factory.Milestone.Review`): ONE paid
# call in Opus judges the screens at every width against the rubric and the chosen tile, after
# the mechanical pass approved. `enabled: false` approves without calling. `second_model`
# (FAB-705.14): when the first approves, another model judges blind and the lower score per line
# stands; `nil` turns it off.
config :factory, :milestone_review, %{model: "opus-5", enabled: true, second_model: "sonnet-5"}

# Visual foundation (FAB-405.7, `Factory.Queue.Worker.Plan`): in a project with
# `_management/DESIGN.md`, the task of lowest code whose areas match these globs (with no earlier
# one done) runs its FIRST builder dispatch on the builder's `reinforced` model: the look is
# decided there and the other screens copy it. `enabled: false` keeps every first run on `base`.
config :factory, :visual_foundation, enabled: true

config :factory, :visual_foundation_globs, ~w(**/tokens/** tokens/** **/tailwind* tailwind*
                                              **/theme* **/*.css **/layout* **/components/ui/**
                                              **/styles* **/colors* **/palette* **/typography*
                                              **/theme/** **/themes/** **/ui/tokens.*
                                              **/tui/tokens.* **/styles/tokens.*
                                              **/design/tokens.*)

# Mechanical interface gate of the verifier (FAB-404.10, `Factory.InterfaceGate`). On a screen
# task only the pattern detector (`npx impeccable@4.9.2 detect`) runs over the task's files;
# the rendered page (overflow-x, overlap, empty-area) belongs to the conception, the milestone
# and the milestone's corrective task. `blocking` lists the rule ids that fail the task
# (`priv/interface_gate/rules.md`); the rest is a warning. The font rule `font-outside-contract`
# (FAB-404.14) runs on the milestone's pages only: text in a family that is not in DESIGN.md or
# did not load. In a project with DESIGN.md the colour rule `colour-literal-outside-theme`
# (FAB-404.13) also runs, on any surface: a warning to the reviewer until it is measured and
# listed here. Off in the test environment: the real
# detector downloads a package.
config :factory, :interface_gate,
  enabled: config_env() != :test,
  blocking:
    ~w(overflow-x overlap empty-area script-error content-hidden-at-rest font-outside-contract)

# Configure LiveView
config :phoenix_live_view,
  # the attribute set on all root tags. Used for Phoenix.LiveView.ColocatedCSS.
  root_tag_attribute: "phx-r"

# Configure esbuild (the version is required)
config :esbuild,
  version: "0.25.4",
  factory: [
    args:
      ~w(js/app.js --bundle --target=es2022 --outdir=../priv/static/assets/js --external:/fonts/* --external:/images/* --alias:@=.),
    cd: Path.expand("../assets", __DIR__),
    env: %{"NODE_PATH" => [Path.expand("../deps", __DIR__), Mix.Project.build_path()]}
  ]

# Configure tailwind (the version is required)
config :tailwind,
  version: "4.3.0",
  factory: [
    args: ~w(
      --input=assets/css/app.css
      --output=priv/static/assets/css/app.css
    ),
    cd: Path.expand("..", __DIR__),
    env: %{"NODE_PATH" => [Path.expand("../deps", __DIR__), Mix.Project.build_path()]}
  ]

# Configure Elixir's Logger
config :logger, :default_formatter,
  format: "$time $metadata[$level] $message\n",
  metadata: [:request_id]

# Use Jason for JSON parsing in Phoenix
config :phoenix, :json_library, Jason

# Silences LiveView's colocated-assets symlink warning (creating symlinks on Windows needs admin
# rights). Safe because this project uses no colocated hooks/js/css.
config :phoenix_live_view, :colocated_assets, disable_symlink_warning: true

# Explicit location of the PostgreSQL client binaries (`pg_dump`, `pg_restore`), never the PATH:
# a client of the wrong version produces dumps that fail at restore time.
config :factory, :pg_bin, System.get_env("FACTORY_PG_BIN", "C:/pgsql/18/bin")

# Data directory of the local PostgreSQL cluster started by `mix factory.db start`.
config :factory, :pg_data, System.get_env("FACTORY_PG_DATA", "C:/pgsql/data")

# The judge of finish (FAB-705.16, `Factory.Milestone.Craft`): sees only screens and real products'
# references. The reference images are not versioned (third-party rights): `dir` holds them
# (`DESIGN_REFERENCES_DIR`); without it the references go in text only.
config :factory, :craft_judge, %{model: "opus-5", enabled: true}
config :factory, :design_references, dir: nil

# Import environment specific config. This must remain at the bottom
# of this file so it overrides the configuration defined above.
import_config "#{config_env()}.exs"
