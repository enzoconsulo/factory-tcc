defmodule Factory.SimulatedUsers.Browser.Fake do
  @moduledoc """
  The scripted browser double: screens declared by the test, one `Agent` per test.

      screens = %{
        "/" => %{snapshot: ~s(link "Entrar"), on: %{{"click", "Entrar"} => "/login"}},
        "/login" => %{snapshot: ~s(textbox "E-mail"), on: %{}}
      }

      {:ok, fake} = Fake.start(screens: screens)
      Session.run(persona, tasks, browser: Fake, browser_opts: [fake: fake], ...)

  `goto/2` takes a screen name as the path; an action `{kind, name}` listed in the current
  screen's `on:` moves to its screen, any other is `{:error, :no_such_element}`. `success` is
  a screen name: `satisfied?/2` is true when the current screen is it; a `%{"role", "name"}`
  success (the shape of `tasks.json`, which the real browser checks) is true when the current
  screen's snapshot has the line `role "name"`. With
  `raise_on_act: true`, `act/2` raises (a browser that crashes mid-session).

  Every `open`, `goto`, `act` and `close` lands in `log/1`, so the test can check that what
  was opened was closed and which actions reached the browser.
  """

  @behaviour Factory.SimulatedUsers.Browser

  @doc "Starts the scripted browser of one test. `opts`: `:screens`, `:raise_on_act`."
  @spec start(keyword()) :: {:ok, pid()}
  def start(opts) do
    Agent.start_link(fn ->
      %{
        screens: Keyword.fetch!(opts, :screens),
        raise_on_act: Keyword.get(opts, :raise_on_act, false),
        current: nil,
        open: 0,
        log: []
      }
    end)
  end

  @doc "What reached the browser, in order: `:open`, `{:goto, path}`, `{:act, action}`, `:close`."
  @spec log(pid()) :: [term()]
  def log(fake), do: Agent.get(fake, &Enum.reverse(&1.log))

  @doc "Whether some `open` was not closed yet."
  @spec open?(pid()) :: boolean()
  def open?(fake), do: Agent.get(fake, &(&1.open > 0))

  @impl true
  def open(opts) do
    fake = Keyword.fetch!(opts, :fake)
    Agent.update(fake, &%{record(&1, :open) | open: &1.open + 1})
    {:ok, fake}
  end

  @impl true
  def goto(fake, path) do
    Agent.get_and_update(fake, fn state ->
      state = record(state, {:goto, path})

      if Map.has_key?(state.screens, path),
        do: {:ok, %{state | current: path}},
        else: {{:error, {:no_such_path, path}}, state}
    end)
  end

  @impl true
  def snapshot(fake) do
    Agent.get(fake, fn
      %{current: nil} -> {:error, :no_page}
      state -> {:ok, state.screens[state.current].snapshot}
    end)
  end

  @impl true
  def act(fake, action) do
    if Agent.get(fake, & &1.raise_on_act), do: raise("scripted browser crash")

    Agent.get_and_update(fake, fn state ->
      state = record(state, {:act, action})
      on = if state.current, do: state.screens[state.current].on, else: %{}

      case Map.fetch(on, {action["kind"], action["name"]}) do
        {:ok, screen} -> {:ok, %{state | current: screen}}
        :error -> {{:error, :no_such_element}, state}
      end
    end)
  end

  @impl true
  def satisfied?(fake, %{"role" => role, "name" => name}) do
    Agent.get(fake, fn
      %{current: nil} -> false
      state -> String.contains?(state.screens[state.current].snapshot, ~s(#{role} "#{name}"))
    end)
  end

  def satisfied?(fake, success), do: Agent.get(fake, &(&1.current == success))

  @impl true
  def close(fake) do
    Agent.update(fake, &%{record(&1, :close) | open: max(&1.open - 1, 0)})
  end

  defp record(state, event), do: %{state | log: [event | state.log]}
end
