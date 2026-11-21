defmodule Factory.Provider do
  @moduledoc """
  The boundary between the factory's governance and the model vendor. Gates, the cycle limit
  and per-turn accounting work the same behind this contract, whoever answers on the other
  side.

  Adapters:

    * `Factory.Provider.Fake` — deterministic double, no network, no cost (used by tests);
    * `Factory.Provider.ClaudeCLI` — the default for operation, runs on the subscription;
    * `Factory.Provider.MessagesAPI` — direct HTTP, with control over cache and TTL.

  The contract is a single synchronous function for ONE turn. Repeating, counting turns and
  deciding to stop belong to the agent loop, not to the adapter.
  """

  alias Factory.Provider.Request
  alias Factory.Provider.Response
  alias Factory.Provider.Usage

  @doc """
  Performs ONE turn: sends the request and returns the response with that turn's usage.

  Returns `{:error, term}` instead of raising: the loop must tell quota from refusal from
  network failure.

  When a session already spent tokens before failing (e.g. `:timeout` or
  `:outside_confinement` after real model turns), the adapter wraps the reason as
  `{:error, {:with_usage, reason, %Usage{}}}` so the loop can record the cost. That includes the
  quota wall (`{:error, {:with_usage, {:quota, reopens_at}, usage}}`) when its session measured
  usage. `chat/2` below hands direct callers the bare wall.
  """
  @callback chat(request :: Request.t(), opts :: keyword()) ::
              {:ok, Response.t()}
              | {:error, {:with_usage, reason :: term(), Usage.t()}}
              | {:error, term()}

  @doc """
  The adapter's family:

    * `:full_agent` — the adapter runs its own tool loop and permissions (e.g.
      `claude --print`); the factory sends ONE request and executes no tools;
    * `:model_endpoint` — the adapter only talks to the model; the factory executes the
      tools and governs the loop.

  Optional; resolve it with `Factory.Provider.family/1`, which applies the default.
  """
  @callback family() :: :full_agent | :model_endpoint

  @optional_callbacks family: 0

  @doc "The configured provider, or `Factory.Provider.Fake` (the default used by the suite)."
  @spec configured() :: module()
  def configured do
    Application.get_env(:factory, :provider, Factory.Provider.Fake)
  end

  @doc """
  The family of the given adapter, defaulting to `:model_endpoint`. An adapter that does not
  declare `family/0` falls on the strict path, where the factory's confinement and budget
  apply: failing towards safety.
  """
  @spec family(module()) :: :full_agent | :model_endpoint
  def family(module) do
    if Code.ensure_loaded?(module) and function_exported?(module, :family, 0) do
      module.family()
    else
      :model_endpoint
    end
  end

  @doc "Chats with the configured provider."
  @spec chat(Request.t(), keyword()) :: {:ok, Response.t()} | {:error, term()}
  def chat(request, opts \\ []) do
    case chat_paid(request, opts) do
      # One place for every caller that matches the bare wall (conception, planner, the
      # canary): they have no usage row to write, and the wall is all they act on.
      {:error, {:with_usage, {:quota, _reopens_at} = wall, _usage}} -> {:error, wall}
      other -> other
    end
  end

  @doc """
  Like `chat/2`, but the quota wall keeps the usage its session measured
  (`{:error, {:with_usage, {:quota, reopens_at}, usage}}`), for the caller that records spend
  (the security audit). Callers that only act on the wall use `chat/2`.
  """
  @spec chat_paid(Request.t(), keyword()) :: {:ok, Response.t()} | {:error, term()}
  def chat_paid(request, opts \\ []), do: configured().chat(request, opts)

  defmodule Block do
    @moduledoc """
    A prompt-prefix block. `cache_breakpoint: true` tells the adapter that this block closes
    a stable segment; only `MessagesAPI` acts on it. The mark lives in the request so prefix
    bytes can be tested without network.
    """

    @type t :: %__MODULE__{text: String.t(), cache_breakpoint: boolean()}

    defstruct text: "", cache_breakpoint: false
  end

  defmodule Usage do
    @moduledoc """
    What ONE turn consumed: the same numbers as the `usages` table. The split between
    input, cache read and cache write is mandatory, never a single total.
    """

    @type t :: %__MODULE__{
            input_tokens: non_neg_integer(),
            cache_write_tokens: non_neg_integer(),
            cache_read_tokens: non_neg_integer(),
            output_tokens: non_neg_integer(),
            duration_ms: non_neg_integer() | nil,
            cache_ttl: :no_cache | :five_minutes | :one_hour,
            reported_cost_usd: float() | nil
          }

    defstruct input_tokens: 0,
              cache_write_tokens: 0,
              cache_read_tokens: 0,
              output_tokens: 0,
              duration_ms: nil,
              cache_ttl: :no_cache,
              reported_cost_usd: nil
  end

  defmodule Request do
    @moduledoc """
    Everything an adapter needs for one turn.

    `prefix` is the stable part (tools, role doctrine, project index), in blocks ordered from
    most to least stable; `messages` is the conversation history. Editing the prefix
    invalidates the cache for everything after it.

    `vocabulary`, when set, is an explicit list of internal tool names from
    `Factory.Tools.Catalog` (e.g. `["write"]`) that `Factory.Provider.ClaudeCLI` uses instead
    of the role's vocabulary, so a task that does not need `run` can start with fewer
    privileges. `nil` (the default) derives the vocabulary from `role`.
    """

    alias Factory.Provider.Block

    @type message :: %{role: :user | :assistant | :system, content: term()}

    @type t :: %__MODULE__{
            model: String.t(),
            role: String.t(),
            vocabulary: [String.t()] | nil,
            prefix: [Block.t()],
            messages: [message()],
            tools: [map()],
            max_turns: pos_integer()
          }

    defstruct model: "haiku-4.5",
              role: "builder",
              vocabulary: nil,
              prefix: [],
              messages: [],
              tools: [],
              max_turns: 30
  end

  defmodule Response do
    @moduledoc """
    What came back from ONE turn.

    The loop reads `stop_reason` to decide whether to repeat: `:tool_use` means there is work
    to do before the next turn; the others end it. `:max_tokens` and `:max_turns` are the
    same budget overrun reported by different families: `:max_tokens` by a `:model_endpoint`
    adapter (`MessagesAPI`), `:max_turns` by a `:full_agent` adapter (`ClaudeCLI`).

    `final_text` is what the agent CONCLUDED, when the adapter knows it better than the blocks
    say: a `:full_agent` response holds the blocks of every turn of the session, so its
    conclusion is not the join of all the text. `nil` means "derive it from `blocks`".

    `turns` is how many model turns the response covered: 1 for a `:model_endpoint` adapter, the
    session's own count for a `:full_agent` one. The loop's turn cap counts RESPONSES, not this.
    """

    alias Factory.Provider.Usage

    @type stop_reason ::
            :end_turn
            | :tool_use
            | :max_tokens
            | :max_turns
            | :refusal

    @type t :: %__MODULE__{
            blocks: [map()],
            stop_reason: stop_reason(),
            usage: Usage.t(),
            final_text: String.t() | nil,
            turns: pos_integer()
          }

    defstruct blocks: [], stop_reason: :end_turn, usage: %Usage{}, final_text: nil, turns: 1
  end
end
