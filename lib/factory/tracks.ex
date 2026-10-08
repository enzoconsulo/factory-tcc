defmodule Factory.Tracks do
  @moduledoc """
  Which track a project follows, decided by a single fact: its `domain`.

  The factory builds any artifact; software is the best calibrated one, not the only one. What
  separates the two tracks is how "done" is proven: in software the mechanical proof comes for
  free (the program runs or breaks); elsewhere it does not.

  A missing (`nil`) or `"software"` domain always means `:software`; any other value means
  `:generic`. The pipeline roles (`:builder`, `:verifier`, `:reviewer`) are the same in both
  tracks — only the agent that serves each role changes (`agent/2`). Software agents never read
  the generic doctrine.
  """

  @typedoc "The two tracks the factory knows."
  @type t :: :software | :generic

  @typedoc "The three pipeline roles, the same in both tracks."
  @type role :: :builder | :verifier | :reviewer

  @software "software"

  @agents %{
    software: %{builder: "executor", verifier: "tester", reviewer: "reviewer"},
    generic: %{builder: "builder", verifier: "checker", reviewer: "generic-reviewer"}
  }

  @doc """
  The track for this `domain`: `nil` or `"software"` -> `:software`; anything else -> `:generic`.

  ## Examples

      iex> Factory.Tracks.for_domain(nil)
      :software

      iex> Factory.Tracks.for_domain("software")
      :software

      iex> Factory.Tracks.for_domain("presentation")
      :generic
  """
  @spec for_domain(String.t() | nil) :: t()
  def for_domain(nil), do: :software
  def for_domain(@software), do: :software
  def for_domain(_other), do: :generic

  @doc """
  The name of the agent that serves this role on this track.

  ## Examples

      iex> Factory.Tracks.agent(:software, :verifier)
      "tester"

      iex> Factory.Tracks.agent(:generic, :verifier)
      "checker"
  """
  @spec agent(t(), role()) :: String.t()
  def agent(track, role), do: @agents |> Map.fetch!(track) |> Map.fetch!(role)

  @doc """
  The doctrine file that governs this track.

  ## Examples

      iex> Factory.Tracks.doctrine(:software)
      "_system/LIBRARIES.md"
  """
  @spec doctrine(t()) :: String.t()
  def doctrine(:software), do: "_system/LIBRARIES.md"
  def doctrine(:generic), do: "_system/DOMAINS.md"
end
