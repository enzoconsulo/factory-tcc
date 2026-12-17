defmodule Factory.RawFile do
  @moduledoc """
  The `File` calls the factory makes per dispatch, with raw file access, so they never queue on
  `file_server_2` (FAB-503.5).

  Each one is the `File` function of the same name with the same answer and the same error
  (`File.Error`/`File.CopyError` with the same action): `mkdir_p/1` is `File.mkdir_p/1`'s walk
  over `:prim_file.make_dir/1` (`:file.make_dir/1` takes no `:raw`; `:prim_file` is what the
  server itself calls), `ls/1` lists with `:prim_file.list_dir/1`, `cp!/2` copies raw and
  carries the mode over as `File.cp/2` does, `rm_rf/1` walks and removes
  with `:prim_file`. Single files read and written raw need nothing
  here: `:file.read_file(path, [:raw])`, `File.write(path, content, [:raw])`,
  `File.exists?(path, [:raw])` and `File.dir?(path, [:raw])`.
  """

  @doc "`File.mkdir_p/1`, raw."
  @spec mkdir_p(Path.t()) :: :ok | {:error, File.posix() | :badarg}
  def mkdir_p(path), do: path |> IO.chardata_to_string() |> do_mkdir_p()

  @doc "`File.mkdir_p!/1`, raw."
  @spec mkdir_p!(Path.t()) :: :ok
  def mkdir_p!(path) do
    case mkdir_p(path) do
      :ok ->
        :ok

      {:error, reason} ->
        raise File.Error,
          reason: reason,
          action: "make directory (with -p)",
          path: IO.chardata_to_string(path)
    end
  end

  @doc "`File.ls/1`, raw."
  @spec ls(Path.t()) :: {:ok, [String.t()]} | {:error, File.posix()}
  def ls(path) do
    case :prim_file.list_dir(IO.chardata_to_string(path)) do
      {:ok, names} -> {:ok, Enum.map(names, &IO.chardata_to_string/1)}
      {:error, _reason} = error -> error
    end
  end

  @doc "`File.ls!/1`, raw."
  @spec ls!(Path.t()) :: [String.t()]
  def ls!(path) do
    case ls(path) do
      {:ok, names} ->
        names

      {:error, reason} ->
        raise File.Error,
          reason: reason,
          action: "list directory",
          path: IO.chardata_to_string(path)
    end
  end

  @doc """
  `File.cp!/2` between two different paths, raw: the destination is overwritten (the default
  `on_conflict` of `File.cp/3`) and gets the mode of the source.
  """
  @spec cp!(Path.t(), Path.t()) :: :ok
  def cp!(source, destination) do
    source = IO.chardata_to_string(source)
    destination = IO.chardata_to_string(destination)

    with :ok <- copy(source, destination),
         :ok <- copy_mode(source, destination) do
      :ok
    else
      {:error, reason} ->
        raise File.CopyError,
          reason: reason,
          action: "copy",
          source: source,
          destination: destination
    end
  end

  @doc """
  `File.rm_rf/1`, raw: the same walk (a link is removed, never followed; an entry that cannot be
  removed does not stop its siblings), the same answer, and a read-only file on Windows is made
  writable and removed, as `File.rm/1` does.
  """
  @spec rm_rf(Path.t()) :: {:ok, [binary()]} | {:error, File.posix() | :badarg, binary()}
  def rm_rf(path), do: path |> IO.chardata_to_string() |> do_rm_rf([])

  defp do_rm_rf(path, acc) do
    case :prim_file.read_link_info(path) do
      {:ok, info} when elem(info, 2) == :directory ->
        acc = Enum.reduce(entries(path), acc, &rm_entry(Path.join(path, &1), &2))
        removed(:prim_file.del_dir(path), path, acc)

      # A link to a directory is a directory on Windows (`rmdir`), a file elsewhere.
      {:ok, info} when elem(info, 2) == :symlink ->
        case :prim_file.del_dir(path) do
          :ok -> {:ok, [path | acc]}
          {:error, _} -> removed(delete(path), path, acc)
        end

      {:ok, _info} ->
        removed(delete(path), path, acc)

      {:error, reason} when reason in [:enoent, :enotdir] ->
        {:ok, acc}

      {:error, reason} ->
        {:error, reason, path}
    end
  end

  defp entries(path) do
    case ls(path) do
      {:ok, names} -> names
      {:error, _reason} -> []
    end
  end

  defp rm_entry(path, acc) do
    case do_rm_rf(path, acc) do
      {:ok, acc} -> acc
      {:error, _reason, _path} -> acc
    end
  end

  defp removed(:ok, path, acc), do: {:ok, [path | acc]}
  defp removed({:error, :enoent}, _path, acc), do: {:ok, acc}
  defp removed({:error, reason}, path, _acc), do: {:error, reason, path}

  # `File.rm/1`: on Windows a read-only file answers `:eacces`; it gets the write bit and goes.
  defp delete(path) do
    case :prim_file.delete(path) do
      {:error, :eacces} = error -> writable_and_deleted(path, :os.type()) || error
      other -> other
    end
  end

  defp writable_and_deleted(path, {:win32, _}) do
    case :prim_file.read_file_info(path) do
      {:ok, info} when elem(info, 3) in [:read, :none] ->
        # `:file.change_mode/2`: a `#file_info{}` with only the mode set.
        mode = :erlang.make_tuple(14, :undefined, [{1, :file_info}, {8, elem(info, 7) + 0o200}])
        with :ok <- :prim_file.write_file_info(path, mode), do: :prim_file.delete(path)

      _other ->
        nil
    end
  end

  defp writable_and_deleted(_path, _os), do: nil

  # `File.mkdir_p/1` of Elixir 1.19: every level from the top is made, an existing one is fine
  # only when it is a directory.
  defp do_mkdir_p("/"), do: :ok

  defp do_mkdir_p(path) do
    parent = Path.dirname(path)

    if parent == path do
      :ok
    else
      with :ok <- do_mkdir_p(parent), do: make_dir(path)
    end
  end

  defp make_dir(path) do
    case :prim_file.make_dir(path) do
      {:error, :eexist} -> if File.dir?(path, [:raw]), do: :ok, else: {:error, :enotdir}
      other -> other
    end
  end

  # `:file.copy/2` given two NAMES asks `file_server_2` to copy, `[:raw]` or not; between two
  # devices opened raw it copies in this process. The source is opened first, as there.
  defp copy(source, destination) do
    with {:ok, from} <- :file.open(source, [:read, :binary, :raw]) do
      copied = copy_into(from, destination)
      _ = :file.close(from)
      copied
    end
  end

  defp copy_into(from, destination) do
    with {:ok, to} <- :file.open(destination, [:write, :binary, :raw]) do
      copied = :file.copy(from, to)
      _ = :file.close(to)
      with {:ok, _bytes} <- copied, do: :ok
    end
  end

  # `File.cp/3`'s `copy_file_mode`: the destination's own stat with the source's mode.
  defp copy_mode(source, destination) do
    with {:ok, from} <- stat(source),
         {:ok, to} <- stat(destination) do
      record = File.Stat.to_record(%{to | mode: from.mode})
      :file.write_file_info(destination, record, [:raw, time: :posix])
    end
  end

  defp stat(path) do
    with {:ok, info} <- :file.read_file_info(path, [:raw, time: :posix]),
         do: {:ok, File.Stat.from_record(info)}
  end
end
