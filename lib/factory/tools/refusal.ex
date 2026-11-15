defmodule Factory.Tools.Refusal do
  @moduledoc """
  The one table from a tool refusal reason to the sentence the model reads.

  A bare `refused: :outside_areas` costs a turn: the model has to guess what to do next. Each
  sentence here says what is wrong AND what to do instead. Reasons without an entry keep the
  plain `inspect/1` text.
  """

  @doc "The sentence for `reason`; `root` (optional) is the project root, named in confinement refusals."
  @spec message(term(), Path.t() | nil) :: String.t()
  def message(reason, root \\ nil)

  def message({:outside_areas, areas}, _root) when is_list(areas),
    do: "path is not one of this task's areas: " <> Enum.join(areas, ", ")

  def message(:outside_areas, _root), do: "path is not one of this task's areas"

  def message({:invalid_ci_json, message}, _root),
    do: "_management/ci.json was not written, the result is invalid: #{message}"

  def message(:outside_confinement, nil),
    do: "outside_confinement: path leaves the project root; use a path relative to it"

  def message(:outside_confinement, root),
    do:
      "outside_confinement: path leaves the project root #{root}; " <>
        "use a path relative to it"

  def message(:target_missing, _root),
    do: "not found; read the file again, it may have changed"

  def message({:target_ambiguous, count}, _root),
    do: "appears #{count} times; include surrounding lines to make it unique"

  def message(:target_ambiguous, _root),
    do: "appears more than once; include surrounding lines to make it unique"

  def message(:battery_busy, _root),
    do:
      "the project's battery is running in another task's tree; " <>
        "run it again in a few minutes"

  def message({:binary_file, size}, _root), do: "binary file, #{size} bytes; not shown"

  def message({:not_utf8, encoding}, _root),
    do:
      "file is #{if encoding == :utf16, do: "UTF-16", else: "Latin-1"}, not UTF-8: edit would " <>
        "change its encoding; rewrite it with write if that is intended"

  def message({:shell_metacharacters, arg}, _root),
    do:
      "this program runs through cmd on Windows: arguments cannot carry & | < > ^ % or quotes " <>
        "(got #{arg}); run one plain command and read its output instead of piping or " <>
        "redirecting it"

  def message(text, _root) when is_binary(text), do: text
  def message(reason, _root), do: inspect(reason)
end
