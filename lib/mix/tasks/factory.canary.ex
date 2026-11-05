defmodule Mix.Tasks.Factory.Canary do
  @shortdoc "A/B canary: measures one catalog entry against hidden criteria"

  @moduledoc """
  Runs the lean A/B canary of `Factory.Canary` on the configured provider (this SPENDS quota:
  2 x N builder runs).

      mix factory.canary node-core --n 10

  The first argument is the catalog entry id. Prints the table per criterion, the mean score of
  each arm and the verdict. The measured result for the 7 catalog entries (n=10 per arm) is in
  the E7 report. The rules live in `Factory.Canary`; this task is only the shell.
  """

  use Mix.Task

  alias Factory.Canary
  alias Factory.Catalog

  @impl Mix.Task
  def run(args) do
    {opts, rest} = OptionParser.parse!(args, strict: [n: :integer])
    n = Keyword.get(opts, :n, 1)

    entry =
      case rest do
        [id] -> id
        _ -> Mix.raise("usage: mix factory.canary <entry> --n N")
      end

    if Catalog.get(entry) == nil, do: Mix.raise("no catalog entry named #{entry}")
    if n < 1, do: Mix.raise("--n must be at least 1")

    Mix.Task.run("app.start")
    Mix.shell().info(Canary.render(Canary.run(entry, n)))
  end
end
