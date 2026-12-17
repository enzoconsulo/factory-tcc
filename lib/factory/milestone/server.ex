defmodule Factory.Milestone.Server do
  @moduledoc """
  The milestone starts the app the project declares, waits for its port, hands the URL to the
  milestone check and kills the whole tree on ANY exit (FAB-705.3).

  The declaration is the `serve` stage of `_management/ci.json`:

      {"name": "serve", "command": "npm run start", "port": 4173, "ready_timeout_ms": 60000}

  The command passes the same allowlist as a criterion (`Factory.Criteria.Allowlist`), and runs
  with `PORT=<port>` added to its environment, through `Factory.Tools.Command.start/4`.

  | situation | result |
  |---|---|
  | no `ci.json`, no `serve` stage, or a `ci.json` that breaks the schema of `Factory.Management.CiFile` (logged) | `fun.(nil)`: nothing starts (the behaviour before this module) |
  | refused command, port above 65535 | `{:inconclusive, result}`: the criterion is broken, not the delivery |
  | the port ALREADY answers | `{:inconclusive, result}` with `reason: :port_in_use`; nothing starts, nothing is killed |
  | the app exits before the port opens, and its log says the port was taken (`EADDRINUSE`, read by `Factory.Criteria.FailureClass.port_in_use?/1`) | `{:inconclusive, result}` with `reason: :port_in_use`: someone else took the port between the check and the app's `listen` (FAB-503.8) |
  | the app exits before the port opens, for any other reason | `{:failed, result}`: the app does not start, which is the delivery's fault |
  | `ready_timeout_ms` runs out with the app alive | `{:failed, result}` |
  | the port answers | whatever `fun.(%{url: url, port: N})` returns, `url` being `http://127.0.0.1:N` or, when only the IPv6 loopback answers, `http://[::1]:N` |

  `result` has the shape of a criterion result that `Factory.Conception.Phases` already records
  (`command`, `exit_status`, `output` with the tail of the app's log, `refusal`), plus `reason`.

  Teardown lives in an `after`: a return, `raise`, `throw` or `exit` of `fun` stops the tree and
  then waits up to 5 s for the port to stop answering (a port still answering is logged, the
  result is unchanged). The exception of `fun` is re-raised, never swallowed. An owner killed
  outright (`Process.exit(pid, :kill)`) skips the `after`; the guardian of
  `Factory.Tools.Command` kills the tree then.

  A process the factory did not launch is never killed (the rule of `Factory.Tools.Guards`):
  that is why a busy port is checked BEFORE starting anything. The check does not see a port
  held by a process that does not answer, nor two projects that declare the same port (3000,
  4173 and 5173 are everybody's defaults) starting together: the app that loses the race says
  so in its log, and that reads as the busy port it is.

  ## A task's criteria (R-E3e)

  The verifier of a TASK runs its mechanical pass through `run_criteria/3`: the criteria marked
  `needs_app: true` (`Factory.Tasks.Criterion`) run inside ONE `with_server/3`, with the URL in
  `FACTORY_APP_URL`; the rest exactly as `Factory.Criteria.run/3`, before the app starts.

  ## A phase's milestone (R-Z50)

  The roadmap command of a phase runs the same way, BEFORE `with_server/3`, with the app down
  (a red or inconclusive command is the verdict and nothing starts); the app is up only for what
  follows it: the quality gates, the usage script, the package and the screens. A command that
  runs a `gate:*` stage (`Factory.Milestone.Gates.runs_gate?/2`) runs inside it.
  """

  require Logger

  alias Factory.Capacity
  alias Factory.Criteria
  alias Factory.Criteria.Allowlist
  alias Factory.Criteria.FailureClass
  alias Factory.Management.CiFile
  alias Factory.Tools.Command

  @stage "serve"
  @default_ready_timeout_ms 60_000
  @probe_ms 250
  # Windows retries a connection to a closed local port about every 500 ms: a 500 ms probe gave up
  # on retries the app had just accepted (1 cut, 6 dropped in 200 starts; 0 at 300 ms, R-Z3c).
  @connect_ms 300
  @stop_wait_ms 5_000
  @tail_bytes 8 * 1024

  @typedoc "A valid `serve` declaration."
  @type spec :: %{
          command: String.t(),
          argv: [String.t()],
          port: 1..65_535,
          ready_timeout_ms: pos_integer()
        }

  @typedoc "Why a declaration cannot be used."
  @type declaration_error ::
          {:refused, Allowlist.reason()} | :invalid_port | :invalid_ready_timeout

  @typedoc "What the milestone records when the server did not get to `fun`."
  @type result :: %{
          command: String.t() | nil,
          exit_status: integer() | nil,
          output: String.t(),
          refusal: Allowlist.reason() | nil,
          reason: atom() | tuple()
        }

  @doc """
  The `serve` stage of `_management/ci.json`, validated.

  ## Examples

      iex> Factory.Milestone.Server.declared("path/that/does/not/exist")
      :none
  """
  @spec declared(Path.t()) :: {:ok, spec()} | :none | {:error, declaration_error()}
  def declared(root) do
    case root |> CiFile.load() |> CiFile.stage(@stage) do
      nil -> :none
      stage -> validate(stage)
    end
  end

  defp validate(stage) do
    command = stage |> Map.get("command") |> to_string() |> String.trim()

    with {:ok, argv} <- allowed(command),
         {:ok, port} <- port(Map.get(stage, "port")),
         {:ok, ready} <- ready_timeout(Map.get(stage, "ready_timeout_ms")) do
      {:ok, %{command: command, argv: argv, port: port, ready_timeout_ms: ready}}
    end
  end

  defp allowed(command) do
    case Allowlist.check(command) do
      {:ok, argv} -> {:ok, argv}
      {:refused, reason} -> {:error, {:refused, reason}}
    end
  end

  defp port(port) when is_integer(port) and port in 1..65_535, do: {:ok, port}
  defp port(_other), do: {:error, :invalid_port}

  defp ready_timeout(nil), do: {:ok, @default_ready_timeout_ms}
  defp ready_timeout(ms) when is_integer(ms) and ms > 0, do: {:ok, ms}
  defp ready_timeout(_other), do: {:error, :invalid_ready_timeout}

  @doc """
  Runs `fun` with the declared app up, and the app down again afterwards (see the moduledoc).

  `opts` exists for tests: `:probe_ms` (250) between port probes and `:stop_wait_ms` (5 000)
  for the port to close after the stop.
  """
  @spec with_server(Path.t(), (map() | nil -> term()), keyword()) :: term()
  def with_server(root, fun, opts \\ []) do
    case declared(root) do
      :none ->
        fun.(nil)

      {:error, reason} ->
        {:inconclusive, declaration_result(root, reason)}

      {:ok, spec} ->
        # The app server is a heavy command of the machine (`Factory.Capacity.heavy/2`,
        # FAB-503.7): it holds its slot while up, and the criteria run inside it re-enter it.
        if answering_host(spec.port),
          do: {:inconclusive, port_in_use(spec)},
          else: heavy_start_and_run(root, spec, fun, opts)
    end
  end

  @doc """
  The mechanical pass of a task (`Factory.Criteria.run/3`) with the app up for the criteria
  that need it, results in the criteria's order.

  The unmarked criteria run first, as always. The marked ones run inside ONE `with_server/3` on
  `root` (the task's tree), with `FACTORY_APP_URL=http://127.0.0.1:<port>` (or
  `http://[::1]:<port>`, when only the IPv6 loopback answers) added to each command; the app
  goes down as soon as they are done. When the app cannot be put up, each marked criterion gets
  the verdict without running:

  | the server | marked criterion |
  |---|---|
  | no `serve` stage | `:failed` (`:delivery`): it needs the app, and the project declares none |
  | the app exits or does not answer in time | `:failed` (`:delivery`), with the app's log |
  | busy port, before the start or in the log of the app that exited | `:inconclusive` (`:environment`) |
  | refused or invalid declaration | `:inconclusive` (`:broken_tool`): the declaration needs fixing |

  `opts` goes to `Factory.Criteria.run/3`; `:probe_ms` and `:stop_wait_ms` also to
  `with_server/3`.
  """
  @spec run_criteria([Criteria.criterion()], Path.t(), keyword()) :: [Criteria.result()]
  def run_criteria(criteria, root, opts \\ []) do
    {marked, plain} =
      criteria
      |> Enum.with_index()
      |> Enum.split_with(fn {criterion, _i} -> Map.get(criterion, :needs_app, false) end)

    plain_results = run_indexed(plain, root, opts)
    marked_results = if marked == [], do: [], else: with_app(marked, root, opts)

    (plain_results ++ marked_results)
    |> Enum.sort_by(&elem(&1, 1))
    |> Enum.map(&elem(&1, 0))
  end

  defp run_indexed([], _root, _opts), do: []

  defp run_indexed(indexed, root, opts) do
    {criteria, positions} = Enum.unzip(indexed)
    criteria |> Criteria.run(root, opts) |> Enum.zip(positions)
  end

  defp with_app(marked, root, opts) do
    run = fn
      nil ->
        {:no_server, without_app(marked, :failed, :delivery, nil, no_serve_text())}

      server ->
        env = [{"FACTORY_APP_URL", server.url} | Keyword.get(opts, :env, [])]
        {:ran, run_indexed(marked, root, Keyword.put(opts, :env, env))}
    end

    case with_server(root, run, Keyword.take(opts, [:probe_ms, :stop_wait_ms])) do
      {:ran, results} ->
        results

      {:no_server, results} ->
        results

      {:failed, result} ->
        without_app(marked, :failed, :delivery, result.exit_status, result.output)

      {:inconclusive, result} ->
        class = if result.reason == :port_in_use, do: :environment, else: :broken_tool
        without_app(marked, :inconclusive, class, nil, inconclusive_text(result))
    end
  end

  defp no_serve_text do
    "the project declares no serve stage in _management/ci.json (`name`, `command`, `port`); " <>
      "the criterion was not run"
  end

  defp inconclusive_text(%{refusal: refusal} = result) when not is_nil(refusal),
    do: "the serve command `#{result.command}` was refused: #{refusal}"

  defp inconclusive_text(result), do: result.output

  defp without_app(marked, state, class, exit_status, output) do
    Enum.map(marked, fn {criterion, position} ->
      {%{
         text: criterion.text,
         command: criterion.command,
         state: state,
         refusal: nil,
         class: class,
         rerun: false,
         implicit: Map.get(criterion, :implicit, false),
         output: "needs the app up — " <> output,
         exit_status: exit_status,
         mirror: false
       }, position}
    end)
  end

  defp heavy_start_and_run(root, spec, fun, opts),
    do: Capacity.heavy(fn -> start_and_run(root, spec, fun, opts) end)

  defp start_and_run(root, spec, fun, opts) do
    [program | args] = spec.argv

    # Trees share one dependency store and one TEMP, and a bundler cache keyed by path serves the
    # first tree's paths to the next: the app gets a temporary directory of its own tree.
    # shortcut: cold bundler cache on every start; keep the directory per tree and remove it with
    # the worktree when start time matters
    tmp = Command.temp_path("srv-#{:erlang.phash2(root)}", "")
    File.mkdir_p!(tmp)

    env = [{"PORT", Integer.to_string(spec.port)} | for(v <- ~w(TEMP TMP TMPDIR), do: {v, tmp})]

    case Command.start(root, program, args, activate: true, env: env) do
      {:ok, handle} ->
        try do
          case await(handle, spec, deadline(spec), opts) do
            {:ready, host} -> fun.(%{url: "http://#{host}:#{spec.port}", port: spec.port})
            {:failed, _result} = failed -> failed
            {:inconclusive, _result} = inconclusive -> inconclusive
          end
        after
          teardown(handle, spec.port, opts)
          File.rm_rf(tmp)
        end

      {:error, reason} ->
        _ = File.rm_rf(tmp)

        {:inconclusive,
         result(
           spec.command,
           nil,
           "could not start the app: #{inspect(reason)}",
           {:start, reason}
         )}
    end
  end

  defp deadline(spec), do: System.monotonic_time(:millisecond) + spec.ready_timeout_ms

  # Process first, port second: an app that died does not get its port probed again, and an app
  # that answers on the last probe before the deadline is ready, not late.
  defp await(handle, spec, deadline, opts) do
    case Command.status(handle) do
      {:exited, code} ->
        exited(handle, spec, code)

      :running ->
        host = answering_host(spec.port)

        cond do
          host ->
            {:ready, host}

          System.monotonic_time(:millisecond) >= deadline ->
            line =
              "the app did not answer on port #{spec.port} within #{spec.ready_timeout_ms} ms"

            {:failed, result(spec.command, nil, with_tail(handle, line), :not_ready)}

          true ->
            Process.sleep(Keyword.get(opts, :probe_ms, @probe_ms))
            await(handle, spec, deadline, opts)
        end
    end
  end

  # An app that lost its port to someone else (the log says `EADDRINUSE`) is the machine's
  # problem, like a port that already answered; any other early exit is the delivery's.
  defp exited(handle, spec, code) do
    line = "the app exited with status #{inspect(code)} before answering on port #{spec.port}"
    output = with_tail(handle, line)

    if FailureClass.port_in_use?(log_tail(handle.log)) do
      busy = output <> "; its log says someone else took the port"
      {:inconclusive, result(spec.command, code, busy, :port_in_use)}
    else
      {:failed, result(spec.command, code, output, :exited)}
    end
  end

  defp teardown(handle, port, opts) do
    :ok = Command.stop(handle)
    wait_ms = Keyword.get(opts, :stop_wait_ms, @stop_wait_ms)
    stop_at = System.monotonic_time(:millisecond) + wait_ms

    unless closed_by?(port, stop_at, Keyword.get(opts, :probe_ms, @probe_ms)) do
      Logger.warning(
        "the app (pid #{inspect(handle.os_pid)}) still answers on port #{port} " <>
          "#{wait_ms} ms after being stopped"
      )
    end
  end

  defp closed_by?(port, stop_at, probe_ms) do
    cond do
      is_nil(answering_host(port)) ->
        true

      System.monotonic_time(:millisecond) >= stop_at ->
        false

      true ->
        Process.sleep(probe_ms)
        closed_by?(port, stop_at, probe_ms)
    end
  end

  # IPv4 first, so an app on both families gets the url it always got; `::1` because `localhost`
  # resolves there on some machines (Node 24 on Windows), and a literal so the url means the same
  # to every reader (R-Z20). Literal addresses in each call: the e2 guard reads them.
  defp answering_host(port) do
    cond do
      opened?(:gen_tcp.connect({127, 0, 0, 1}, port, [], @connect_ms)) -> "127.0.0.1"
      opened?(:gen_tcp.connect({0, 0, 0, 0, 0, 0, 0, 1}, port, [:inet6], @connect_ms)) -> "[::1]"
      true -> nil
    end
  end

  defp opened?({:ok, socket}), do: :gen_tcp.close(socket) == :ok
  defp opened?({:error, _reason}), do: false

  # The log's tail first and the verdict last: the milestone record keeps only the LAST lines.
  defp with_tail(handle, line) do
    case log_tail(handle.log) do
      "" -> line
      tail -> String.trim_trailing(tail) <> "\n" <> line
    end
  end

  defp log_tail(path) do
    with {:ok, %{size: size}} <- File.stat(path),
         {:ok, device} <- File.open(path, [:read, :binary]) do
      try do
        offset = max(size - @tail_bytes, 0)

        case :file.pread(device, offset, size - offset) do
          {:ok, data} -> data
          _eof_or_error -> ""
        end
      after
        File.close(device)
      end
    else
      _missing -> ""
    end
  end

  defp declaration_result(root, {:refused, refusal}) do
    %{result(serve_command(root), nil, "", :refused) | refusal: refusal}
  end

  defp declaration_result(root, reason) do
    text = "the serve stage of _management/ci.json is invalid: #{inspect(reason)}"
    result(serve_command(root), nil, text, reason)
  end

  defp serve_command(root) do
    case root |> CiFile.load() |> CiFile.stage(@stage) do
      %{"command" => command} when is_binary(command) -> command
      _other -> nil
    end
  end

  defp port_in_use(spec) do
    text =
      "port #{spec.port} already answers before the app started; " <>
        "nothing was started and nothing was killed"

    result(spec.command, nil, text, :port_in_use)
  end

  defp result(command, exit_status, output, reason) do
    %{command: command, exit_status: exit_status, output: output, refusal: nil, reason: reason}
  end
end
