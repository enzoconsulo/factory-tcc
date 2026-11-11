defmodule Factory.SimulatedUsers.SessionTest do
  @moduledoc """
  The usability session of one persona (FAB-705.4, layer a): one test per rule of the card.
  Success is MEASURED by the browser, never taken from the persona's word.
  """

  use ExUnit.Case, async: true

  alias Factory.Provider.Fake
  alias Factory.SimulatedUsers.Browser.Fake, as: Browser
  alias Factory.SimulatedUsers.Persona
  alias Factory.SimulatedUsers.Profile
  alias Factory.SimulatedUsers.Session
  alias Factory.SimulatedUsers.Session.Result

  @question "O que este produto faz e para quem?"

  @screens %{
    "/" => %{
      snapshot: ~s(heading "Início"\nlink "Entrar"),
      on: %{{"click", "Entrar"} => "/login", {"press", "Entrar"} => "/login"}
    },
    "/login" => %{
      snapshot: ~s(textbox "E-mail"\nbutton "Continuar"),
      on: %{{"fill", "E-mail"} => "/login-filled"}
    },
    "/login-filled" => %{
      snapshot: ~s(textbox "E-mail" value "ana@x.com"\nbutton "Continuar"),
      on: %{{"click", "Continuar"} => "/painel"}
    },
    "/painel" => %{snapshot: ~s(heading "Painel"), on: %{}}
  }

  @enter %{
    id: "t1",
    goal: "Entrar no painel",
    start_path: "/",
    success: "/painel",
    ideal_steps: 3
  }

  defp profile(overrides) do
    struct!(
      %Profile{
        id: "u01",
        age_band: :"30-49",
        digital_familiarity: :high,
        hurry: :medium,
        skepticism: :low,
        accessibility: :none,
        device: :desktop,
        audience: :target
      },
      overrides
    )
  end

  defp persona(overrides \\ []) do
    %Persona{
      profile: profile(overrides),
      narrative: "Ana, gerente de um salão, usa o computador todo dia.",
      cannot: ["usar atalhos de teclado"],
      usage: %{input: 0, output: 0}
    }
  end

  defp reply(map, usage \\ []) do
    Fake.response(
      [blocks: [%{type: :text, text: Jason.encode!(map)}]] ++
        Keyword.merge([input_tokens: 100, cache_read_tokens: 0, output_tokens: 20], usage)
    )
  end

  defp act(kind, name, thought \\ "vou tentar") do
    reply(%{"thought" => thought, "action" => %{"kind" => kind, "name" => name}})
  end

  defp answer, do: reply(%{"answer" => "Um sistema para marcar horário."})
  defp answers, do: reply(%{"answers" => ["Travei no login.", "Mais fácil."]})

  defp run(persona, tasks, script, fake_opts \\ []) do
    {:ok, needle} = Fake.start(script: script)
    {:ok, fake} = Browser.start(Keyword.put_new(fake_opts, :screens, @screens))

    result =
      Session.run(persona, tasks,
        browser: Browser,
        browser_opts: [fake: fake],
        needle: needle,
        model: "sonnet-4.5"
      )

    {result, needle, fake}
  end

  defp contents(needle), do: Enum.map(Fake.seen(needle), &List.last(&1.messages).content)

  test "(a) a script that reaches the success screen in 3 steps succeeds with steps: 3" do
    script = [act("click", "Entrar"), answer(), act("fill", "E-mail"), act("click", "Continuar")]
    {result, _needle, fake} = run(persona(), [@enter], script ++ [answers()])

    assert {:ok, %Result{tasks: [task]} = session} = result
    assert %{id: "t1", success?: true, steps: 3, ideal_steps: 3, stop: :satisfied} = task
    assert task.stuck == nil
    assert [%{question: @question}, _, _] = session.interview
    refute Browser.open?(fake)
  end

  test "(b) the persona saying done without the browser satisfied is a failure, with stuck" do
    script = [act("click", "Entrar"), answer(), act("done", nil, "acho que terminei"), answers()]
    {result, _needle, _fake} = run(persona(), [@enter], script)

    assert {:ok, %Result{tasks: [task]}} = result
    assert %{success?: false, steps: 2} = task
    assert task.stop != :satisfied
    assert task.stuck.screen =~ ~s(textbox "E-mail")
    assert task.stuck.element == "Entrar"
    assert task.stuck.last_thought == "acho que terminei"
  end

  test "(c) 25 answers that never get there stop at :step_cap after exactly 25 action calls" do
    script = [act("click", "Nada"), answer()] ++ List.duplicate(act("click", "Nada"), 24)
    {result, needle, _fake} = run(persona(), [@enter], script ++ [answers()])

    assert {:ok, %Result{tasks: [task]}} = result
    assert %{success?: false, steps: 25, stop: :step_cap} = task
    assert needle |> contents() |> Enum.count(&(&1 =~ "Entrar no painel")) == 25
    assert length(Fake.seen(needle)) == 27
  end

  test "(d) high token use in task 1 cuts task 2 with :token_cap and no call" do
    first = %{@enter | start_path: "/login-filled"}
    second = %{@enter | id: "t2"}
    heavy = reply(%{"action" => %{"kind" => "click", "name" => "Continuar"}}, heavy_usage())

    {result, needle, fake} = run(persona(), [first, second], [heavy])

    assert {:ok, %Result{tasks: [t1, t2], usage: usage}} = result
    assert t1.success?
    assert %{id: "t2", success?: false, steps: 0, stop: :token_cap} = t2
    assert usage == %{input: 150_000, output: 60_000}
    assert length(Fake.seen(needle)) == 1
    refute {:goto, "/"} in Browser.log(fake)
  end

  defp heavy_usage, do: [input_tokens: 150_000, cache_read_tokens: 0, output_tokens: 60_000]

  test "(e) a keyboard profile's click never reaches the browser" do
    task = %{@enter | success: "/login", ideal_steps: 1}
    script = [act("click", "Entrar"), answer(), act("press", "Entrar"), answers()]

    {result, needle, fake} = run(persona(accessibility: :keyboard), [task], script)

    assert {:ok, %Result{tasks: [%{success?: true, steps: 2}]}} = result
    kinds = for {:act, action} <- Browser.log(fake), do: action["kind"]
    assert kinds == ["press"]
    assert Enum.at(contents(needle), 2) =~ "teclado"
  end

  test "(f) the question about the product is the 2nd request, after the first screen" do
    script = [act("click", "Entrar"), answer(), act("fill", "E-mail"), act("click", "Continuar")]
    {_result, needle, _fake} = run(persona(), [@enter], script ++ [answers()])

    [first, second | _] = contents(needle)
    refute first =~ @question
    assert first =~ ~s(link "Entrar")
    assert second =~ @question
  end

  test "(g) a provider error mid-run returns the partial result and closes the browser" do
    script = [act("click", "Entrar"), answer(), {:error, :script_exhausted}]
    {result, _needle, fake} = run(persona(), [@enter, %{@enter | id: "t2"}], script)

    assert {:error, {:provider, :script_exhausted}, %Result{tasks: [task]}} = result
    assert %{id: "t1", success?: false} = task
    assert List.last(Browser.log(fake)) == :close
    refute Browser.open?(fake)
  end

  test "(g) an exception in the browser still closes it" do
    {:ok, needle} = Fake.start(script: [act("click", "Entrar"), answer()])
    {:ok, fake} = Browser.start(screens: @screens, raise_on_act: true)

    assert_raise RuntimeError, fn ->
      Session.run(persona(), [@enter],
        browser: Browser,
        browser_opts: [fake: fake],
        needle: needle,
        model: "sonnet-4.5"
      )
    end

    assert List.last(Browser.log(fake)) == :close
    refute Browser.open?(fake)
  end

  test "(h) task 2 carries the summary of task 1, and a new run carries nothing" do
    first = %{@enter | start_path: "/login-filled", ideal_steps: 1}
    second = %{@enter | id: "t2", goal: "Mudar a senha"}

    script = fn ->
      [act("click", "Continuar"), answer(), act("give_up", nil, "desisto"), answers()]
    end

    {result, needle, _fake} = run(persona(), [first, second], script.())
    assert {:ok, %Result{tasks: [%{success?: true}, %{success?: false, stop: :gave_up}]}} = result

    task_two = needle |> contents() |> Enum.find(&(&1 =~ "Mudar a senha"))
    assert task_two =~ "tarefa 1: Entrar no painel — conseguiu"

    {_again, needle2, _fake2} = run(persona(), [first, second], script.())
    [first_message | _] = contents(needle2)
    refute first_message =~ "tarefa 1:"
  end

  test "three unreadable answers in a row end the task as :unreadable" do
    garbage = Fake.response(blocks: [%{type: :text, text: "hmm"}])
    script = [garbage, answer(), garbage, garbage, answers()]

    {result, needle, _fake} = run(persona(), [@enter], script)

    assert {:ok, %Result{tasks: [%{success?: false, steps: 3, stop: :unreadable}]}} = result
    assert Enum.at(contents(needle), 2) =~ "não foi lida"
  end
end
