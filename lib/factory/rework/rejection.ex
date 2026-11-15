defmodule Factory.Rework.Rejection do
  @moduledoc """
  The `<last-rejection>` block of a rework message: what the gate that rejected the task wrote,
  so the builder does not redo the work blind. Pure.

  After a refused commit (`:commit`) the block is the refusal line and the advice of ITS kind:
  files outside the areas, a `_management/ci.json` that breaks the schema, or a manifest that
  declares dependencies with no lockfile (FAB-407.16).

  The block is bounded (`limit/0`, ~6 KB): a stored report can be arbitrarily large, and the
  builder's context is not the place to pour it. For the verifier, each failed criterion keeps
  its command and the TAIL of its output, because a failing run says what failed at the end;
  for the reviewer, the findings are kept whole up to the limit.
  """

  alias Factory.Criteria

  @limit 6_000
  @min_output 150
  @cut_mark "[... cut ...]"
  @commit_advice "Only the task's areas may change: revert the other files, or report a `blocker` if the task needs them."
  @ci_advice "Fix _management/ci.json to the form the line above names (the factory reads it in every later role) and finish again; the other files of the task are fine."
  @lock_advice "Run the installer the line above names, in this tree, so the lockfile it writes is part of this task's areas, and finish again."

  @doc "The size bound of the block's body, in bytes."
  @spec limit() :: pos_integer()
  def limit, do: @limit

  @doc """
  The block for the rejection of `gate` at cycle `number`, from the gate's recorded `report`.
  `nil` when there is nothing to show.
  """
  @spec block(:verifier | :reviewer | :commit, integer() | nil, String.t() | nil) ::
          String.t() | nil
  def block(gate, number, report) when is_binary(report) do
    case String.trim(report) do
      "" -> nil
      text -> wrap(gate, number, body(gate, text))
    end
  end

  def block(_gate, _number, _report), do: nil

  defp wrap(gate, number, body) do
    ~s(<last-rejection gate="#{gate}" cycle="#{number}">\n#{body}\n</last-rejection>)
  end

  defp body(:verifier, text) do
    case Criteria.failed_from_report(text) do
      [] -> head(text)
      failed -> failed_body(failed)
    end
  end

  defp body(:reviewer, text), do: head(text)

  # A refused commit: only the line that says which files were outside the areas.
  defp body(:commit, text) do
    lines =
      text
      |> String.split("\n")
      |> Enum.filter(&String.starts_with?(&1, "commit refused"))
      |> Enum.join("\n")

    head(lines) <> "\n" <> advice(lines)
  end

  defp advice(lines) do
    cond do
      lines =~ "commit refused: _management/ci.json invalid" -> @ci_advice
      lines =~ "there is no lockfile" -> @lock_advice
      true -> @commit_advice
    end
  end

  defp head(text) do
    if byte_size(text) <= @limit do
      text
    else
      String.slice(text, 0, @limit) <> "\n" <> @cut_mark
    end
  end

  # Every failed criterion gets an equal share of the limit for its output tail; criteria that
  # still do not fit are dropped, and the block says how many.
  defp failed_body(failed) do
    share = max(div(@limit - 700, length(failed)) - overhead(), @min_output)
    entries = Enum.map(failed, &entry(&1, share))

    {kept, omitted} = fit(entries, @limit, [])

    note =
      case omitted do
        0 -> []
        count -> ["[#{count} more failed criteria omitted to fit the limit]"]
      end

    cut_note =
      if Enum.any?(failed, &(String.length(&1.output) > share)), do: [cut_notice()], else: []

    Enum.join(kept ++ note ++ cut_note, "\n\n")
  end

  defp overhead, do: 120

  defp cut_notice, do: "(output cut to its tail #{@cut_mark} to fit ~#{div(@limit, 1000)} KB)"

  defp entry(%{text: text, command: command, output: output}, share) do
    header = "- #{text}\n  command: `#{command}`"

    case tail(output, share) do
      "" -> header
      shown -> header <> "\n  output:\n```\n" <> shown <> "\n```"
    end
  end

  defp tail(output, share) do
    if String.length(output) <= share do
      output
    else
      @cut_mark <> "\n" <> String.slice(output, -share, share)
    end
  end

  defp fit([], _room, acc), do: {Enum.reverse(acc), 0}

  defp fit([entry | rest] = all, room, acc) do
    # reserve room for the notes appended after the entries
    if byte_size(entry) + 2 <= room - 160 or acc == [] do
      fit(rest, room - byte_size(entry) - 2, [entry | acc])
    else
      {Enum.reverse(acc), length(all)}
    end
  end
end
