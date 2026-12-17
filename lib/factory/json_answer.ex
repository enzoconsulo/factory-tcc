defmodule Factory.JsonAnswer do
  @moduledoc """
  Reads a JSON object out of a model's free-text answer (FAB-407.4).

  The answer is the LAST json object that carries the required key: the model narrates between
  tool turns, may fence the answer or not, may fence twice, may add prose after it and may
  mention braces in prose. A single greedy fence regex broke on each of those (FAB-707.17,
  FAB-407.4). Candidates tried: the whole text, each fenced block, and every balanced `{...}`
  span (outermost only, ignoring braces inside strings) of those.
  """

  @doc "The last decodable object of `text` that has `key`, or `{:error, :not_json}`."
  @spec decode(String.t(), String.t()) :: {:ok, map()} | {:error, :not_json}
  def decode(text, key) do
    with {:ok, map, _source} <- locate(text, key), do: {:ok, map}
  end

  @doc "Like `decode/2`, also returning the JSON source string it came from."
  @spec locate(String.t(), String.t()) :: {:ok, map(), String.t()} | {:error, :not_json}
  def locate(text, key) when is_binary(text) do
    fenced = for [_all, body] <- Regex.scan(~r/```(?:json)?\s*(.*?)```/s, text), do: body

    candidates = [text | fenced] ++ Enum.flat_map([text | fenced], &json_objects/1)

    candidates
    |> Enum.map(&{Jason.decode(&1), &1})
    |> Enum.filter(&match?({{:ok, %{^key => _}}, _source}, &1))
    |> List.last()
    |> case do
      {{:ok, map}, source} -> {:ok, map, source}
      nil -> {:error, :not_json}
    end
  end

  # Every balanced `{...}` span of `text` (outermost only), ignoring braces inside strings.
  defp json_objects(text) do
    text |> String.graphemes() |> scan_objects({0, :code, []}, []) |> Enum.reverse()
  end

  # State: {depth, :code | :string | :escape, chars of the open object, reversed}.
  defp scan_objects([], _state, found), do: found

  defp scan_objects([ch | rest], state, found) do
    case step(ch, state) do
      {:done, json} -> scan_objects(rest, {0, :code, []}, [json | found])
      next -> scan_objects(rest, next, found)
    end
  end

  defp step("{", {0, _mode, _acc}), do: {1, :code, ["{"]}
  defp step(_ch, {0, _mode, _acc}), do: {0, :code, []}
  defp step(ch, {depth, :escape, acc}), do: {depth, :string, [ch | acc]}
  defp step(<<92>> = ch, {depth, :string, acc}), do: {depth, :escape, [ch | acc]}
  defp step(<<34>> = ch, {depth, :string, acc}), do: {depth, :code, [ch | acc]}
  defp step(ch, {depth, :string, acc}), do: {depth, :string, [ch | acc]}
  defp step(<<34>> = ch, {depth, :code, acc}), do: {depth, :string, [ch | acc]}
  defp step("{", {depth, :code, acc}), do: {depth + 1, :code, ["{" | acc]}
  defp step("}", {1, :code, acc}), do: {:done, IO.iodata_to_binary(Enum.reverse(["}" | acc]))}
  defp step("}", {depth, :code, acc}), do: {depth - 1, :code, ["}" | acc]}
  defp step(ch, {depth, :code, acc}), do: {depth, :code, [ch | acc]}
end
