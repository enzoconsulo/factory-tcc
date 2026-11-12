defmodule Factory.Index.RawWildcard do
  @moduledoc """
  `Path.wildcard/1` with raw file access, so a walk never queues on `file_server_2` (FAB-503.5).

  Same engine, same answer: `Path.wildcard/1` is `:filelib.wildcard/2` over `Path.Wildcard`,
  whose three callbacks go through the file server; these are the same three callbacks with
  `[:raw]` (and `:prim_file.list_dir/1`, which is what the server itself calls). Patterns,
  sorted order, hidden entries left out and links followed stay exactly those of
  `Path.wildcard/1` without `:match_dot`.
  """

  @doc "The paths matching `glob`, sorted — what `Path.wildcard(glob)` returns."
  @spec wildcard(Path.t()) :: [String.t()]
  def wildcard(glob) do
    glob
    |> String.to_charlist()
    |> :filelib.wildcard(__MODULE__)
    |> Enum.map(&IO.chardata_to_string/1)
  end

  # `:filelib` callbacks — the ones of `Path.Wildcard`, raw.

  @doc false
  def read_link_info(file), do: :file.read_link_info(file, [:raw])

  @doc false
  def read_file_info(file), do: :file.read_file_info(file, [:raw])

  # `list_dir` has no `:raw` option: `:prim_file` is the call the file server makes for it.
  @doc false
  def list_dir(dir) do
    case :prim_file.list_dir(dir) do
      {:ok, files} -> {:ok, for(file <- files, hd(file) != ?., do: file)}
      other -> other
    end
  end
end
