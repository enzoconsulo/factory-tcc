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
    size = byte_size(output)

    if size > @limit do
      omitted = size - @head - @tail

      clean(binary_part(output, 0, @head)) <>
        "\n[... #{omitted} bytes omitted ...]\n" <>
        clean(binary_part(output, size - @tail, @tail))
    else
      clean(output)
    end
  end

  defp clean(binary), do: String.replace_invalid(binary, "")
end
