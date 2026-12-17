defmodule Factory.Quiet do
  @moduledoc """
  The application brought up QUIET, for a command line (FAB-505.2).

  `mix factory.{canary,conceive,plan,roadmap}` need the Repo, the PubSub, the agents and the
  `Task.Supervisor`, but not the factory that runs: started as a server, the application gives
  back orphaned jobs, gives a job to every task without one, restarts the enabled autopilots and
  sweeps the worktrees of every project in the database (`Factory.Boot`), and its Oban queues
  execute jobs of any project — inside a process that dies when the command ends.

  In the quiet mode:

    * `:boot_recovery` is `false`: `Factory.Boot` does nothing and logs no `boot:` line;
    * Oban starts with NO queue and NO plugin: whoever inserts a job still inserts it (it stays
      `available` in the database for a running factory to pick up), nobody executes one here;
    * `Factory.Capacity` scales no queue (there is none);
    * the rest starts as always.

  Two doors to the same mode: `start!/0`, the only place a task of `lib/mix/tasks/` starts the
  application (a guard test locks it), and `FACTORY_QUIET=1`, read by `config/runtime.exs`, for
  `mix run` and `iex -S mix`. Without either, `mix phx.server` boots as before.

  When a quiet process exits having left new jobs in the database, it prints one line:
  `N job(s) enqueued; a running factory picks them up`. Without a new job, nothing.
  """

  import Ecto.Query, only: [from: 2]

  alias Factory.Repo

  require Logger

  @doc """
  Loads the configuration, enters the quiet mode and only then starts the application. The
  single point through which a command-line task brings the application up.

  An application already running (the suite, or a task called from `iex -S mix`) is left as it
  is: the mode only decides how the application boots, and entering it afterwards would only
  leave a running server believing it has no queue.
  """
  @spec start!() :: :ok
  def start! do
    Mix.Task.run("app.config")
    if not started?(), do: enter()
    Mix.Task.run("app.start")
    :ok
  end

  defp started?, do: List.keymember?(Application.started_applications(), :factory, 0)

  @doc "Puts the quiet configuration (`config/2`) into the `:factory` application env."
  @spec enter() :: :ok
  def enter do
    :factory
    |> Application.get_all_env()
    |> config(true)
    |> Keyword.take([:quiet, :boot_recovery, Oban])
    |> Enum.each(fn {key, value} ->
      Application.put_env(:factory, key, value, persistent: true)
    end)
  end

  @doc "Is this process in the quiet mode?"
  @spec enabled?() :: boolean()
  def enabled?, do: Application.get_env(:factory, :quiet, false) == true

  @doc """
  The `:factory` env with the quiet mode applied (pure). `quiet? == false` returns `env` as is.
  The same three keys `config/runtime.exs` sets under `FACTORY_QUIET=1`.
  """
  @spec config(keyword(), boolean()) :: keyword()
  def config(env, false), do: env

  def config(env, true) do
    oban =
      env
      |> Keyword.get(Oban, [])
      |> Keyword.put(:queues, false)
      |> Keyword.put(:plugins, false)

    env
    |> Keyword.put(:quiet, true)
    |> Keyword.put(:boot_recovery, false)
    |> Keyword.put(Oban, oban)
  end

  @doc false
  # A child of `Factory.Application` in the quiet mode, right after the Repo: records the last job
  # id and, when the process exits, prints the notice. Leaves no process behind.
  def child_spec(_opts), do: %{id: __MODULE__, start: {__MODULE__, :start_link, []}}

  @doc false
  @spec start_link() :: :ignore
  def start_link do
    since = baseline()
    System.at_exit(fn _status -> report(since) end)
    :ignore
  end

  @doc "The highest `oban_jobs` id now (0 on an empty table, or when it cannot be read)."
  @spec baseline() :: non_neg_integer()
  def baseline do
    Repo.one(from(j in Oban.Job, select: max(j.id))) || 0
  rescue
    _ -> 0
  end

  @doc "How many jobs were inserted after `baseline`."
  @spec new_jobs(non_neg_integer()) :: non_neg_integer()
  def new_jobs(baseline), do: Repo.aggregate(from(j in Oban.Job, where: j.id > ^baseline), :count)

  @doc "The line printed when a quiet command leaves `count` new jobs; `nil` for none."
  @spec notice(non_neg_integer()) :: String.t() | nil
  def notice(0), do: nil
  def notice(count), do: "#{count} job(s) enqueued; a running factory picks them up"

  defp report(since) do
    case since |> new_jobs() |> notice() do
      nil -> :ok
      line -> IO.puts(line)
    end
  rescue
    exception -> Logger.debug("quiet: jobs not counted: #{Exception.message(exception)}")
  catch
    _kind, _reason -> :ok
  end
end
