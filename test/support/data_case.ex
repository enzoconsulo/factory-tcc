defmodule Factory.DataCase do
  @moduledoc """
  This module defines the setup for tests requiring
  access to the application's data layer.

  You may define functions here to be used as helpers in
  your tests.

  Finally, if the test case interacts with the database,
  we enable the SQL sandbox, so changes done to the database
  are reverted at the end of every test. If you are using
  PostgreSQL, you can even run database tests asynchronously
  by setting `use Factory.DataCase, async: true`, although
  this option is not recommended for other databases.
  """

  use ExUnit.CaseTemplate

  using do
    quote do
      alias Factory.Repo

      import Ecto
      import Ecto.Changeset
      import Ecto.Query
      import Factory.DataCase
    end
  end

  setup tags do
    Factory.DataCase.setup_sandbox(tags)
    :ok
  end

  @doc """
  Sets up the sandbox based on the test tags.
  """
  def setup_sandbox(tags) do
    alias Ecto.Adapters.SQL.Sandbox

    pid =
      Sandbox.start_owner!(Factory.Repo,
        shared: not tags[:async],
        ownership_timeout: ownership_timeout(tags)
      )

    on_exit(fn -> Sandbox.stop_owner(pid) end)
  end

  # The connection lives as long as the test may: a test tagged with a `timeout` above the
  # sandbox's 120 s ownership would otherwise lose its connection midway and fail with an
  # `OwnershipError` instead of finishing (R-CI3: verify_batch_test's six runs did, at 124 s).
  @default_ownership_timeout 120_000

  defp ownership_timeout(%{timeout: timeout})
       when is_integer(timeout) and timeout > @default_ownership_timeout,
       do: timeout

  defp ownership_timeout(_tags), do: @default_ownership_timeout

  @doc """
  A helper that transforms changeset errors into a map of messages.

      assert {:error, changeset} = Accounts.create_user(%{password: "short"})
      assert "password is too short" in errors_on(changeset).password
      assert %{password: ["password is too short"]} = errors_on(changeset)

  """
  def errors_on(changeset) do
    Ecto.Changeset.traverse_errors(changeset, fn {message, opts} ->
      Regex.replace(~r"%{(\w+)}", message, fn _, key ->
        opts |> Keyword.get(String.to_existing_atom(key), key) |> to_string()
      end)
    end)
  end
end
