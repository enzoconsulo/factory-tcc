defmodule Mix.Tasks.Factory.Syntax do
  @shortdoc "Checks that an .ex/.exs file is syntactically valid, without running it"

  @moduledoc """
  Checks the syntax of an Elixir file WITHOUT running it.

      mix factory.syntax priv/probes/confinement_cli.exs

  Lets a `verify:` criterion confirm that a probe which uses network or real quota at least
  parses. Exits 0 with a confirmation when the file parses; exits non-zero, reporting
  file/line/column (no raw stacktrace), when it does not parse or the path does not exist.
  """

  use Mix.Task

  @impl Mix.Task
  def run([path]) do
    case File.read(path) do
      {:ok, source} -> check(path, source)
      {:error, reason} -> unreadable_file(path, reason)
    end
  end

  def run(_args) do
    Mix.raise("usage: mix factory.syntax <file.ex|.exs>")
  end

  defp check(path, source) do
    _ = Code.string_to_quoted!(source, file: path)
    Mix.shell().info("valid syntax: #{path}")
  rescue
    error in [SyntaxError, TokenMissingError] ->
      Mix.shell().error(Exception.message(error))
      exit({:shutdown, 1})
  end

  @spec unreadable_file(String.t(), atom()) :: no_return()
  defp unreadable_file(path, reason) do
    Mix.shell().error("could not read #{path}: #{:file.format_error(reason)}")
    exit({:shutdown, 1})
  end
end
