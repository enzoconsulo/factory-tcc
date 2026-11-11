defmodule Factory.Autopilot do
  @moduledoc """
  Finding or starting a project's autopilot process, shared by the panel (which starts it when
  someone opens the page) and `Factory.Boot` (which restarts the ones that were enabled).
  """

  alias Factory.Autopilot.Server

  @doc """
  The pid of the project's autopilot, started under `Factory.Autopilot.Supervisor` when there
  is none yet. `opts` are passed to `Factory.Autopilot.Server.start_link/1` (for example `:dir`).
  """
  @spec ensure_started(term(), keyword()) :: pid()
  def ensure_started(project_id, opts \\ []) do
    case DynamicSupervisor.start_child(
           Factory.Autopilot.Supervisor,
           {Server, Keyword.put(opts, :project_id, project_id)}
         ) do
      {:ok, pid} -> pid
      {:error, {:already_started, pid}} -> pid
    end
  end
end
