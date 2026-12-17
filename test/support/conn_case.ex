defmodule FactoryWeb.ConnCase do
  @moduledoc """
  This module defines the test case to be used by
  tests that require setting up a connection.

  Such tests rely on `Phoenix.ConnTest` and also
  import other functionality to make it easier
  to build common data structures and query the data layer.

  Finally, if the test case interacts with the database,
  we enable the SQL sandbox, so changes done to the database
  are reverted at the end of every test. If you are using
  PostgreSQL, you can even run database tests asynchronously
  by setting `use FactoryWeb.ConnCase, async: true`, although
  this option is not recommended for other databases.
  """

  use ExUnit.CaseTemplate

  using do
    quote do
      # The default endpoint for testing
      @endpoint FactoryWeb.Endpoint

      use FactoryWeb, :verified_routes

      # Import conveniences for testing with connections
      import Plug.Conn
      import Phoenix.ConnTest
      import FactoryWeb.ConnCase
    end
  end

  setup tags do
    Factory.DataCase.setup_sandbox(tags)
    unless tags[:async], do: on_exit(&stop_pilots/0)
    {:ok, conn: Phoenix.ConnTest.build_conn()}
  end

  # The project page starts the project's autopilot under the app's `DynamicSupervisor`, which
  # outlives the test: left alive, it keeps listening to every later dispatch and queries the
  # sandbox with an owner that is already gone, and the crash it takes drags the next test's
  # connection down with it (R-CI32: plan_test lost its ownership). Sync modules run alone, so
  # stopping every child is safe; runs BEFORE the sandbox owner is stopped (on_exit is LIFO).
  defp stop_pilots do
    for {_, pid, _, _} <- DynamicSupervisor.which_children(Factory.Autopilot.Supervisor),
        is_pid(pid),
        do: DynamicSupervisor.terminate_child(Factory.Autopilot.Supervisor, pid)
  end
end
