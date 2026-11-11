defmodule Factory.Queue.Battery do
  @moduledoc """
  The project's battery slot: one at a time, per project, in `:worktree` isolation.

  A worktree isolates FILES, not ports, local databases or caches. The verifier's battery (the
  criteria and the suite) and a builder's rehearsal of the same commands in another task's tree
  would share all of those, so both take this slot, an exclusive entry of `ProjectGate` under the
  key `{:battery, project_id}`, and wait for it in the gate's queue. The gate monitors the caller,
  so a slot is freed even when its holder dies.

  A `slot` is `%{server: keyword, wait_ms: pos_integer | nil}`: `server` is the gate options
  (`server:` of a test instance) and `wait_ms` the longest wait, by default the suite's timeout
  plus a minute.
  """

  alias Factory.Criteria.Suite
  alias Factory.Queue.ProjectGate

  @extra_wait_ms 60_000

  @doc "The gate key of the project's battery."
  @spec key(term()) :: {:battery, term()}
  def key(project_id), do: {:battery, project_id}

  @doc "Takes the slot, waiting for it. `{:busy, reason}` when the wait runs out."
  @spec enter(term(), map()) :: :ok | {:busy, atom()}
  def enter(project_id, slot) do
    wait_ms = slot[:wait_ms] || Suite.default_timeout() + @extra_wait_ms
    ProjectGate.enter(key(project_id), :exclusive, [wait_ms: wait_ms] ++ slot[:server])
  end

  @doc "Gives the slot back. Idempotent."
  @spec leave(term(), map()) :: :ok
  def leave(project_id, slot), do: ProjectGate.leave(key(project_id), slot[:server])
end
