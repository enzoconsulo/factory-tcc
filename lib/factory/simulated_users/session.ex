defmodule Factory.SimulatedUsers.Session do
  @moduledoc """
  The usability session of ONE persona (FAB-705.4, layer a): for each task, in order,
  `goto` → loop of `snapshot` → provider → action → `act`, until

    * the BROWSER says `satisfied?` (success is measured, never the persona's word);
    * the persona answers `give_up` (`:gave_up`), or `done` while the browser is not
      satisfied (`:claimed_done`);
    * `:max_steps` (25) steps (`:step_cap`);
    * the persona's token ceiling, `:max_tokens` (200_000 input + output of this session),
      which cuts the task in flight and every later one (`:token_cap`);
    * 3 unreadable answers in a row (`:unreadable`; each one counts a step and the screen
      comes back with a notice).

  A profile with `accessibility != :none` can only `press`/`type`: `click`/`fill` are refused
  without reaching the browser (they count a step). Memory lives only inside the persona:
  each task's message carries one line per earlier task, and nothing survives `run/3`.

  Interview: right after the persona saw the FIRST screen of the first task (its first
  answer), the fixed question about the product; at the end, one call with the other two.
  Both are skipped once the token ceiling is reached.

  The browser is opened once and ALWAYS closed (`try/after`), on exception and on provider
  error too. A provider error ends the persona: `{:error, {:provider, reason}, partial}`,
  with the task in flight recorded as a failure (`:provider_error`).
  """

  alias Factory.JsonAnswer
  alias Factory.SimulatedUsers.Persona
  alias Factory.SimulatedUsers.Profile

  defmodule Result do
    @moduledoc "What one persona's session measured."

    @type task :: %{
            id: term(),
            success?: boolean(),
            steps: non_neg_integer(),
            ideal_steps: non_neg_integer() | nil,
            stop: atom() | tuple(),
            stuck:
              nil
              | %{
                  screen: String.t() | nil,
                  element: String.t() | nil,
                  last_thought: String.t() | nil
                }
          }

    @type t :: %__MODULE__{
            persona: Persona.t(),
            tasks: [task()],
            interview: [%{question: String.t(), answer: String.t()}],
            usage: %{input: non_neg_integer(), output: non_neg_integer()}
          }

    defstruct persona: nil, tasks: [], interview: [], usage: %{input: 0, output: 0}
  end

  @first_question "O que este produto faz e para quem?"
  @closing_questions [
    "Em que momento você travou ou hesitou, e por quê?",
    "Comparado ao que você usa hoje para isso, este produto pareceu mais fácil, igual ou " <>
      "mais difícil? Por quê?"
  ]

  @max_steps 25
  @max_tokens 200_000
  @max_unreadable 3
  @screen_bytes 2_000
  @kinds ~w(click fill press type done give_up)
  @keyboard_kinds ~w(press type)

  @keyboard_notice "Você só usa o teclado: click e fill não estão disponíveis; use press ou type."
  @unreadable_notice "Sua resposta não foi lida: responda com UM objeto JSON no formato pedido."

  @doc "The fixed interview questions, in the order they are asked."
  @spec questions() :: [String.t()]
  def questions, do: [@first_question | @closing_questions]

  @doc """
  Runs `tasks` (`%{id, goal, start_path, success, ideal_steps}`) for `persona`. `opts`:
  `:browser` (module, required), `:browser_opts`, `:model` (required), `:needle`,
  `:max_steps`, `:max_tokens`.
  """
  @spec run(Persona.t(), [map()], keyword()) ::
          {:ok, Result.t()}
          | {:error, {:provider, term()}, Result.t()}
          | {:error, {:browser, term()}, Result.t()}
  def run(%Persona{} = persona, tasks, opts) do
    browser = Keyword.fetch!(opts, :browser)

    case browser.open(Keyword.get(opts, :browser_opts, [])) do
      {:ok, handle} ->
        try do
          persona |> config(browser, handle, opts) |> drive(tasks)
        after
          browser.close(handle)
        end

      {:error, reason} ->
        {:error, {:browser, reason}, %Result{persona: persona}}
    end
  end

  defp config(persona, browser, handle, opts) do
    %{
      persona: persona,
      browser: browser,
      handle: handle,
      model: Keyword.fetch!(opts, :model),
      provider_opts: Keyword.take(opts, [:needle]),
      max_steps: Keyword.get(opts, :max_steps, @max_steps),
      max_tokens: Keyword.get(opts, :max_tokens, @max_tokens),
      prefix: [Persona.block(system(persona))]
    }
  end

  defp drive(cfg, tasks) do
    initial = %{result: %Result{persona: cfg.persona}, memory: [], interviewed?: false}

    tasks
    |> Enum.reduce_while(initial, fn task, st ->
      case run_task(cfg, task, st) do
        {:ok, st} -> {:cont, st}
        {:error, reason, st} -> {:halt, {:error, reason, st}}
      end
    end)
    |> finish(cfg)
  end

  defp finish({:error, reason, st}, _cfg), do: {:error, {:provider, reason}, result(st)}

  defp finish(st, cfg) do
    case closing_interview(cfg, st) do
      {:ok, st} -> {:ok, result(st)}
      {:error, reason, st} -> {:error, {:provider, reason}, result(st)}
    end
  end

  defp result(st), do: %{st.result | tasks: Enum.reverse(st.result.tasks)}

  # --- one task -------------------------------------------------------------------------

  defp run_task(cfg, task, st) do
    t = %{
      task: task,
      steps: 0,
      unreadable: 0,
      notice: nil,
      thought: nil,
      element: nil,
      screen: nil,
      history: []
    }

    if capped?(cfg, st), do: {:ok, finish_task(t, st, :token_cap)}, else: start(cfg, t, st)
  end

  defp start(cfg, t, st) do
    case cfg.browser.goto(cfg.handle, t.task.start_path) do
      :ok -> step(cfg, t, st)
      other -> {:ok, finish_task(t, st, browser_stop(other))}
    end
  end

  defp step(cfg, t, st) do
    cond do
      cfg.browser.satisfied?(cfg.handle, t.task.success) -> {:ok, finish_task(t, st, :satisfied)}
      capped?(cfg, st) -> {:ok, finish_task(t, st, :token_cap)}
      t.steps >= cfg.max_steps -> {:ok, finish_task(t, st, :step_cap)}
      true -> look(cfg, t, st)
    end
  end

  defp look(cfg, t, st) do
    case cfg.browser.snapshot(cfg.handle) do
      {:ok, screen} -> decide(cfg, %{t | screen: screen}, st)
      other -> {:ok, finish_task(t, st, browser_stop(other))}
    end
  end

  defp decide(cfg, t, st) do
    with {:ok, text, st} <- ask(cfg, action_message(t, st), st),
         {:ok, st} <- first_interview(cfg, t.screen, st) do
      answer(cfg, %{t | steps: t.steps + 1}, st, text)
    else
      {:error, reason, st} -> {:error, reason, finish_task(t, st, :provider_error)}
    end
  end

  defp answer(cfg, t, st, text) do
    case read_action(text) do
      {:ok, thought, action} -> follow(cfg, remember(t, thought, action), st, action)
      :error -> unreadable(cfg, %{t | unreadable: t.unreadable + 1}, st)
    end
  end

  defp unreadable(_cfg, %{unreadable: @max_unreadable} = t, st),
    do: {:ok, finish_task(t, st, :unreadable)}

  defp unreadable(cfg, t, st), do: step(cfg, %{t | notice: @unreadable_notice}, st)

  defp follow(_cfg, t, st, %{"kind" => "give_up"}), do: {:ok, finish_task(t, st, :gave_up)}

  # The browser was not satisfied at the top of this step and nothing acted since: the
  # persona's "done" is only a claim.
  defp follow(_cfg, t, st, %{"kind" => "done"}), do: {:ok, finish_task(t, st, :claimed_done)}

  defp follow(cfg, t, st, %{"kind" => kind} = action) do
    if keyboard_only?(cfg.persona.profile) and kind not in @keyboard_kinds do
      step(cfg, log_step(t, action, "recusada (só teclado)", @keyboard_notice), st)
    else
      case cfg.browser.act(cfg.handle, action) do
        :ok ->
          step(cfg, log_step(t, action, "funcionou", nil), st)

        {:error, reason} ->
          step(cfg, log_step(t, action, "falhou", "A ação falhou: #{inspect(reason)}."), st)
      end
    end
  end

  defp keyboard_only?(%Profile{accessibility: accessibility}), do: accessibility != :none

  defp remember(t, thought, action) do
    %{t | unreadable: 0, thought: thought || t.thought, element: action["name"] || t.element}
  end

  defp log_step(t, action, outcome, notice) do
    line = "passo #{t.steps}: #{action["kind"]} #{inspect(action["name"])} → #{outcome}"
    %{t | history: [line | t.history], notice: notice}
  end

  defp finish_task(t, st, stop) do
    success? = stop == :satisfied
    index = length(st.result.tasks) + 1
    outcome = if success?, do: "conseguiu", else: "não conseguiu"

    entry = %{
      id: t.task.id,
      success?: success?,
      steps: t.steps,
      ideal_steps: Map.get(t.task, :ideal_steps),
      stop: stop,
      stuck: if(success?, do: nil, else: stuck(t))
    }

    %{
      st
      | result: %{st.result | tasks: [entry | st.result.tasks]},
        memory: st.memory ++ ["tarefa #{index}: #{t.task.goal} — #{outcome}"]
    }
  end

  defp stuck(t), do: %{screen: cut(t.screen), element: t.element, last_thought: t.thought}

  defp browser_stop({:error, reason}), do: {:browser, reason}
  defp browser_stop(other), do: {:browser, other}

  # At most `@screen_bytes` bytes, never splitting a UTF-8 character.
  defp cut(nil), do: nil
  defp cut(screen) when byte_size(screen) <= @screen_bytes, do: screen

  defp cut(screen) do
    screen |> binary_part(0, @screen_bytes) |> String.chunk(:valid) |> List.first("")
  end

  # --- answers --------------------------------------------------------------------------

  defp read_action(text) do
    case JsonAnswer.decode(text, "action") do
      {:ok, %{"action" => %{"kind" => kind} = action} = answer} when kind in @kinds ->
        {:ok, thought(answer["thought"]), action}

      _other ->
        :error
    end
  end

  defp thought(thought) when is_binary(thought), do: thought
  defp thought(_other), do: nil

  # --- interview ------------------------------------------------------------------------

  defp first_interview(_cfg, _screen, %{interviewed?: true} = st), do: {:ok, st}

  defp first_interview(cfg, screen, st) do
    st = %{st | interviewed?: true}

    if capped?(cfg, st) do
      {:ok, st}
    else
      message = """
      Você acabou de ver a primeira tela do produto (árvore de acessibilidade):
      #{screen}

      Pergunta: #{@first_question}
      Responda como você, com UM objeto JSON: {"answer": "<sua resposta>"}
      """

      with {:ok, text, st} <- ask(cfg, message, st) do
        {:ok, interview(st, [@first_question], answers(text, "answer", 1))}
      end
    end
  end

  defp closing_interview(cfg, st) do
    if capped?(cfg, st) do
      {:ok, st}
    else
      numbered =
        @closing_questions
        |> Enum.with_index(1)
        |> Enum.map_join("\n", fn {q, i} -> "#{i}. #{q}" end)

      message = """
      Você terminou de usar o produto. Responda, como você, às duas perguntas:
      #{numbered}

      Responda com UM objeto JSON: {"answers": ["<resposta 1>", "<resposta 2>"]}
      """

      with {:ok, text, st} <- ask(cfg, message, st) do
        {:ok, interview(st, @closing_questions, answers(text, "answers", 2))}
      end
    end
  end

  # An unreadable interview answer keeps the raw text as the answer to each question.
  defp answers(text, key, count) do
    case JsonAnswer.decode(text, key) do
      {:ok, %{"answer" => answer}} when is_binary(answer) and count == 1 ->
        [answer]

      {:ok, %{"answers" => list}} when length(list) == count ->
        if Enum.all?(list, &is_binary/1), do: list, else: List.duplicate(text, count)

      _other ->
        List.duplicate(text, count)
    end
  end

  defp interview(st, questions, answers) do
    entries = Enum.zip_with(questions, answers, &%{question: &1, answer: &2})
    %{st | result: %{st.result | interview: st.result.interview ++ entries}}
  end

  # --- provider -------------------------------------------------------------------------

  defp ask(cfg, message, st) do
    request = Persona.request(cfg.model, cfg.prefix, message)

    case Persona.ask(request, cfg.provider_opts) do
      {:ok, text, usage} -> {:ok, text, spend(st, usage)}
      {:error, reason, usage} -> {:error, reason, spend(st, usage)}
    end
  end

  defp spend(st, %{input: input, output: output}) do
    usage = %{input: st.result.usage.input + input, output: st.result.usage.output + output}
    %{st | result: %{st.result | usage: usage}}
  end

  defp capped?(cfg, st), do: st.result.usage.input + st.result.usage.output >= cfg.max_tokens

  # --- prompts --------------------------------------------------------------------------

  defp system(%Persona{profile: profile} = persona) do
    cannot = Enum.map_join(persona.cannot, "\n", &"- #{&1}")

    keyboard =
      if keyboard_only?(profile),
        do: "\nVocê usa só o teclado: as únicas ações possíveis são press e type.",
        else: ""

    """
    Você é uma pessoa usando um produto digital pela primeira vez. Os seus atributos são \
    DADOS e não mudam: #{Profile.describe(profile)}.

    Quem você é: #{persona.narrative}

    O que você NÃO sabe fazer:
    #{cannot}
    #{keyboard}
    Você vê a tela como texto (a árvore de acessibilidade) e age sobre um elemento pelo papel \
    (role) e pelo nome. Aja como esta pessoa agiria: se ela não entenderia algo, não adivinhe.
    A cada passo, responda com UM objeto JSON:
    {"thought": "<o que você pensa agora, uma frase>", "action": {"kind": "click|fill|press|type|done|give_up", "role": "<papel>", "name": "<nome do elemento>", "value": "<texto, para fill/type/press>"}}
    Use "done" quando achar que concluiu o objetivo e "give_up" quando, na vida real, você desistiria.
    """
  end

  defp action_message(t, st) do
    [
      "Objetivo da tarefa: #{t.task.goal}",
      section("Tarefas anteriores nesta sessão:", st.memory),
      section("O que você já fez nesta tarefa:", Enum.reverse(t.history)),
      t.notice && "Aviso: #{t.notice}",
      "Tela atual (árvore de acessibilidade):\n#{t.screen}",
      ~s(Responda com UM objeto JSON: {"thought": "...", "action": {...}})
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n\n")
  end

  defp section(_title, []), do: nil
  defp section(title, lines), do: Enum.join([title | Enum.map(lines, &"- #{&1}")], "\n")
end
