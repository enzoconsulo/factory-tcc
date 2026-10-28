defmodule Mix.Tasks.Factory.Catalog do
  @shortdoc "Validates the curated specialist catalog in priv/specialists/"

  @moduledoc """
  Validates the whole catalog: each entry against the FORMAT (required fields, `id`, word
  range) and the `INDEX.md` table, in both directions.

      mix factory.catalog

  Prints one problem per line and exits non-zero if there is any. Exits zero, printing only
  the confirmation, when the catalog is correct.

  This task is a shell: the whole rule lives in `Factory.Catalog`, which is testable without
  a subprocess.
  """

  use Mix.Task

  alias Factory.Catalog

  @impl Mix.Task
  def run(_args) do
    case Catalog.validate_catalog() do
      [] ->
        Mix.shell().info("catalog ok: no problems")

      problems ->
        Enum.each(problems, fn {file, problem} ->
          Mix.shell().error("#{file}: #{problem}")
        end)

        exit({:shutdown, 1})
    end
  end
end
