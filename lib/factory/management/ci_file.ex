defmodule Factory.Management.CiFile do
  @moduledoc """
  The schema and the ONE reader of a project's `_management/ci.json` (FAB-407.16).

  The file is written by the foundation's builder, never by the factory, and read in a dozen
  places (the profile of every prompt, the suite, the setup of a worktree, the approved prefixes
  of a Windows session, the milestone). Each reader used to decode it with its own tolerance, and
  `stages` written as an object took the verifier down three roles after the file was written.
  Now the form lives here:

  | key | form |
  |---|---|
  | top level | an object; an unknown key is accepted (the project may keep its own) |
  | `stages` | a list of objects, each with `name` and `command` non-empty strings, names unique |
  | `stages[].timeout_ms`, `.port`, `.ready_timeout_ms` | integers greater than 0 |
  | `stages[].fast` | `true` or `false` |
  | `stages[].description`, `ecosystem` | strings |
  | `includes_suite`, `provision`, `private_deps` | lists of non-empty strings |

  `validate/1` answers `:ok` or `{:error, message}`: ONE line, in English, with the key's path
  and the fix (it goes to a tool refusal, a commit refusal and a log line as it is). `read/1`
  never raises; `load/1` is what a tolerant reader calls: an invalid file is read as absent and
  logged with the schema's message, so no reader decides by itself which form it accepts. What
  each key MEANS stays with its reader (`Factory.Milestone.Server` still validates the `serve`
  stage on top of this).

  `Factory.Agents.Tools` refuses a `write`/`edit` whose result breaks the schema, in the session;
  `Factory.Queue.Worker.Commit` refuses the builder's commit as the reserve.
  """

  require Logger

  alias Factory.Management.Paths

  defstruct data: %{}

  @typedoc "A `ci.json` that passed `validate/1`; `data` is the decoded object, as written."
  @type t :: %__MODULE__{data: map()}

  @stages_fix ~s(write "stages": [{"name": "tests", "command": "npm test"}])
  @positive ~w(timeout_ms port ready_timeout_ms)
  @string_lists ~w(includes_suite provision private_deps)

  @doc """
  The path of the file, relative to the project root.

  ## Examples

      iex> Factory.Management.CiFile.path()
      "_management/ci.json"
  """
  @spec path() :: String.t()
  def path, do: Paths.ci()

  @doc "Whether `relative` (a path an agent names, any separator, `./` allowed) is the file."
  @spec path?(String.t()) :: boolean()
  def path?(relative) when is_binary(relative) do
    relative
    |> String.replace("\\", "/")
    |> String.split("/", trim: true)
    |> Enum.reject(&(&1 == "."))
    |> Enum.join("/") == path()
  end

  def path?(_other), do: false

  @doc """
  Checks the text of the file, or its decoded term, against the schema.

  ## Examples

      iex> Factory.Management.CiFile.validate(~s({"stages": [{"name": "tests", "command": "mix test"}]}))
      :ok

      iex> Factory.Management.CiFile.validate(~s({"ecosystem": 1}))
      {:error, ~s(ecosystem must be a string, got the number 1; write "ecosystem": "node")}
  """
  @spec validate(String.t() | term()) :: :ok | {:error, String.t()}
  def validate(text) when is_binary(text) do
    case Jason.decode(text) do
      {:ok, term} ->
        validate_term(term)

      {:error, error} ->
        {:error,
         "the file is not valid JSON (#{one_line(Exception.message(error))}); write one JSON " <>
           ~s(object, e.g. {"stages": [{"name": "tests", "command": "npm test"}]})}
    end
  end

  def validate(term), do: validate_term(term)

  @doc """
  The file of the tree at `root`: `{:ok, ci}`, `:none` when there is none, or `{:error, message}`
  when it breaks the schema (or cannot be read). Never raises. Reads raw, like
  `Factory.Profile` (FAB-503.5): it runs once per dispatch.
  """
  @spec read(Path.t()) :: {:ok, t()} | :none | {:error, String.t()}
  def read(root), do: read_file(Path.join(root, path()))

  @doc "`read/1` for the file at `file` itself (`mix factory.ci` may point anywhere)."
  @spec read_file(Path.t()) :: {:ok, t()} | :none | {:error, String.t()}
  def read_file(file) do
    case :file.read_file(file, [:raw]) do
      {:ok, text} ->
        with :ok <- validate(text), do: {:ok, %__MODULE__{data: Jason.decode!(text)}}

      {:error, reason} when reason in [:enoent, :enotdir] ->
        :none

      {:error, reason} ->
        {:error, "the file could not be read (#{inspect(reason)})"}
    end
  end

  @doc """
  The tolerant read: the valid file, or `nil` when it is absent OR invalid. An invalid one is
  logged once, with the schema's message, and read as absent.
  """
  @spec load(Path.t()) :: t() | nil
  def load(root) do
    case read(root) do
      {:ok, ci} ->
        ci

      :none ->
        nil

      {:error, message} ->
        warn(root, message)
        nil
    end
  end

  @doc "Logs the schema's `message` for the file of `root`, read as absent."
  @spec warn(Path.t(), String.t()) :: :ok
  def warn(root, message) do
    Logger.warning("#{path()} of #{root} is invalid and read as absent: #{message}")
  end

  @doc "The declared stages (decoded maps, string keys), `[]` without file or key."
  @spec stages(t() | nil) :: [map()]
  def stages(%__MODULE__{data: data}), do: Map.get(data, "stages", [])
  def stages(nil), do: []

  @doc "The stage called `name`, or `nil`."
  @spec stage(t() | nil, String.t()) :: map() | nil
  def stage(ci, name), do: Enum.find(stages(ci), &(&1["name"] == name))

  @doc "The declared `ecosystem`, or `nil`."
  @spec ecosystem(t() | nil) :: String.t() | nil
  def ecosystem(%__MODULE__{data: data}), do: Map.get(data, "ecosystem")
  def ecosystem(nil), do: nil

  @doc "The declared `provision` list, or `nil` when the key is absent (an empty list provides nothing)."
  @spec provision(t() | nil) :: [String.t()] | nil
  def provision(%__MODULE__{data: data}), do: Map.get(data, "provision")
  def provision(nil), do: nil

  @doc "The declared `private_deps`, `[]` without them."
  @spec private_deps(t() | nil) :: [String.t()]
  def private_deps(ci), do: list(ci, "private_deps")

  @doc "The declared `includes_suite`, `[]` without them."
  @spec includes_suite(t() | nil) :: [String.t()]
  def includes_suite(ci), do: list(ci, "includes_suite")

  defp list(%__MODULE__{data: data}, key), do: Map.get(data, key, [])
  defp list(nil, _key), do: []

  # --- the schema -----------------------------------------------------------------------------

  defp validate_term(%{} = map) do
    with :ok <- check_stages(map),
         :ok <- check_key(map, "ecosystem", &is_binary/1, "a string", ~s("ecosystem": "node")) do
      check_string_lists(map)
    end
  end

  defp validate_term(other) do
    {:error,
     "the top level must be a JSON object, got #{kind(other)}; write " <>
       ~s({"stages": [{"name": "tests", "command": "npm test"}]})}
  end

  defp check_stages(map) when not is_map_key(map, "stages"), do: :ok

  defp check_stages(%{"stages" => stages}) when is_list(stages) do
    stages
    |> Enum.with_index()
    |> Enum.reduce_while(%{}, fn {stage, index}, seen ->
      with :ok <- check_stage(stage, index),
           :ok <- unique(stage["name"], index, seen) do
        {:cont, Map.put(seen, stage["name"], index)}
      else
        error -> {:halt, error}
      end
    end)
    |> case do
      {:error, _} = error -> error
      _seen -> :ok
    end
  end

  defp check_stages(%{"stages" => other}) do
    {:error,
     ~s(stages must be a list of {"name", "command"} objects, got #{kind(other)}; ) <>
       @stages_fix}
  end

  defp check_stage(%{} = stage, index) do
    at = "stages[#{index}]"

    with :ok <- non_empty(stage, "name", at, ~s("name": "tests")),
         :ok <- non_empty(stage, "command", at, ~s("command": "npm test")),
         :ok <- positives(stage, at),
         :ok <- check_key(stage, "fast", &is_boolean/1, "true or false", ~s("fast": true), at) do
      check_key(stage, "description", &is_binary/1, "a string", ~s("description": "..."), at)
    end
  end

  defp check_stage(other, index) do
    {:error,
     ~s(stages[#{index}] must be a {"name", "command"} object, got #{kind(other)}; ) <>
       @stages_fix}
  end

  defp non_empty(stage, key, at, fix) do
    case Map.fetch(stage, key) do
      {:ok, value} when is_binary(value) ->
        if String.trim(value) == "",
          do: {:error, "#{at}.#{key} must be a non-empty string, got an empty one; write #{fix}"},
          else: :ok

      {:ok, other} ->
        {:error, "#{at}.#{key} must be a non-empty string, got #{kind(other)}; write #{fix}"}

      :error ->
        {:error, "#{at}.#{key} is missing; write #{fix}"}
    end
  end

  defp unique(name, index, seen) do
    case Map.fetch(seen, name) do
      {:ok, first} ->
        {:error,
         ~s(stages[#{index}].name "#{name}" repeats stages[#{first}]; give each stage its own name)}

      :error ->
        :ok
    end
  end

  defp positives(stage, at) do
    Enum.reduce_while(@positive, :ok, fn key, :ok ->
      check = &(is_integer(&1) and &1 > 0)

      case check_key(stage, key, check, "an integer greater than 0", ~s("#{key}": 60000), at) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp check_key(map, key, valid?, expected, fix, at \\ nil) do
    case Map.fetch(map, key) do
      :error ->
        :ok

      {:ok, value} ->
        if valid?.(value),
          do: :ok,
          else: {:error, "#{join(at, key)} must be #{expected}, got #{kind(value)}; write #{fix}"}
    end
  end

  defp check_string_lists(map) do
    Enum.reduce_while(@string_lists, :ok, fn key, :ok ->
      case check_string_list(map, key) do
        :ok -> {:cont, :ok}
        error -> {:halt, error}
      end
    end)
  end

  defp check_string_list(map, key) do
    fix = ~s(write "#{key}": ["..."])

    case Map.fetch(map, key) do
      :error ->
        :ok

      {:ok, list} when is_list(list) ->
        case Enum.find_index(list, &(not (is_binary(&1) and String.trim(&1) != ""))) do
          nil ->
            :ok

          index ->
            {:error,
             "#{key}[#{index}] must be a non-empty string, got #{kind(Enum.at(list, index))}; #{fix}"}
        end

      {:ok, other} ->
        {:error, "#{key} must be a list of strings, got #{kind(other)}; #{fix}"}
    end
  end

  defp join(nil, key), do: key
  defp join(at, key), do: "#{at}.#{key}"

  defp kind(%{}), do: "an object"
  defp kind(list) when is_list(list), do: "a list"
  defp kind(""), do: "an empty string"
  defp kind(text) when is_binary(text), do: "a string"
  defp kind(boolean) when is_boolean(boolean), do: "#{boolean}"
  defp kind(nil), do: "null"
  defp kind(number) when is_number(number), do: "the number #{number}"

  defp one_line(text), do: text |> String.split(~r/\s+/, trim: true) |> Enum.join(" ")
end
