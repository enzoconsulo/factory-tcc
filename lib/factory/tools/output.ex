defmodule Factory.Tools.Output do
  @moduledoc """
  What a command's output looks like to the MODEL.

  A whole `mix test` log enters the session once and is re-read on every following turn. Past
  `@limit` bytes only the head (where the command and its first errors are) and the tail (where
  the summary is) are kept, with a marker between them. The mechanical pass records the full
  output elsewhere; this cap is only on what the tool returns.
  """

  @limit 16_384
  @head 4_096
  @tail 12_288

  @doc "The output as the model should see it: valid text, capped at head + tail."
  @spec for_model(binary()) :: String.t()
  def for_model(output) when is_binary(output) do
    if byte_size(output) > @limit, do: head_tail(output, @head, @tail), else: clean(output)
  end

  @doc """
  The first `head` and the last `tail` bytes of `binary`, with an omitted-bytes marker between
  them; valid text (a cut inside a character drops the broken bytes). Nothing is omitted when
  the binary fits in `head + tail`.

      iex> Factory.Tools.Output.head_tail("abcdef", 2, 2) |> String.split("\\n")
      ["ab", "[... 2 bytes omitted ...]", "ef"]
      iex> Factory.Tools.Output.head_tail("abc", 2, 2)
      "abc"
  """
  @spec head_tail(binary(), non_neg_integer(), non_neg_integer()) :: String.t()
  def head_tail(binary, head, tail) when is_binary(binary) do
    size = byte_size(binary)

    if size > head + tail do
      clean(binary_part(binary, 0, head)) <>
        "\n[... #{size - head - tail} bytes omitted ...]\n" <>
        clean(binary_part(binary, size - tail, tail))
    else
      clean(binary)
    end
  end

  defp clean(binary), do: String.replace_invalid(binary, "")
end
