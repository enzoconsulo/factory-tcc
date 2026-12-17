defmodule Factory.Index.RawWildcard do
  @moduledoc """
  `Path.wildcard/1` with raw file access, so a walk never queues on `file_server_2` (FAB-503.5).

  Same engine, same answer: `Path.wildcard/1` is `:filelib.wildcard/2` over `Path.Wildcard`,
  whose three callbacks go through the file server; these are the same three callbacks with
  `[:raw]` (and `:prim_file.list_dir/1`, which is what the server itself calls). Patterns,
  sorted order, hidden entries left out and links followed stay exactly those of
  `Path.wildcard/1` without `:match_dot`.

  `skip:` names directories the walk does NOT ENTER, at any depth: a caller that would drop
  every path under them afterwards (`node_modules`, `_build`, `deps`...) saves the walk itself,
  which is most of it in a project with its dependencies installed. A FILE with one of those
  names is not a directory and stays.
  """

  # The names to skip, as charlists, for the duration of one walk: `:filelib` takes the callback
  # module as an atom and calls it in the calling process, so the walk's option travels here.
  @skip {__MODULE__, :skip}

  @doc """
  The paths matching `glob`, sorted — what `Path.wildcard(glob)` returns, less what is under a
  directory named in `opts[:skip]`.
  """
  @spec wildcard(Path.t(), keyword()) :: [String.t()]
  def wildcard(glob, opts \\ []) do
    skip = opts |> Keyword.get(:skip, []) |> MapSet.new(&String.to_charlist/1)
    outer = Process.put(@skip, skip)

    try do
      glob
      |> String.to_charlist()
      |> :filelib.wildcard(__MODULE__)
      |> Enum.map(&IO.chardata_to_string/1)
    after
      _ = if outer, do: Process.put(@skip, outer), else: Process.delete(@skip)
    end
  end

  # `:filelib` callbacks — the ones of `Path.Wildcard`, raw.

  @doc false
  def read_link_info(file), do: :file.read_link_info(file, [:raw])

  @doc false
  def read_file_info(file), do: :file.read_file_info(file, [:raw])

  # `list_dir` has no `:raw` option: `:prim_file` is the call the file server makes for it.
  @doc false
  def list_dir(dir) do
    skip = Process.get(@skip) || MapSet.new()

    case :prim_file.list_dir(dir) do
      {:ok, files} -> {:ok, Enum.reject(files, &(hd(&1) == ?. or skipped?(skip, dir, &1)))}
      other -> other
    end
  end

  # Only a DIRECTORY of a skipped name is left out (one raw stat, and only for those names).
  defp skipped?(skip, dir, file) do
    MapSet.member?(skip, file) and
      [dir, file] |> :filename.join() |> IO.chardata_to_string() |> File.dir?([:raw])
  end
end
