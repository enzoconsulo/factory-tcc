defmodule Factory.SimulatedUsers.PersonaTest do
  @moduledoc "The persona narrative: ONE provider call over a profile sampled in code (FAB-705.4)."

  use ExUnit.Case, async: true

  alias Factory.Provider.Fake
  alias Factory.SimulatedUsers.Persona
  alias Factory.SimulatedUsers.Profile

  @product "Agenda online para salões de beleza marcarem horários."

  setup do
    {:ok, [profile | _]} = Profile.sample(5, 11)
    %{profile: profile}
  end

  defp answer(text), do: Fake.response(blocks: [%{type: :text, text: text}])

  test "a valid json answer gives the narrative and what the persona cannot do", %{
    profile: profile
  } do
    json =
      ~s({"narrative": "Ana, 67 anos, usa o celular para falar com a neta.", ) <>
        ~s("cannot": ["copiar e colar", "achar menu escondido"]})

    {:ok, needle} = Fake.start(script: [answer("Aqui está:\n" <> json)])

    assert {:ok, %Persona{} = persona} =
             Persona.build(profile, @product, needle: needle, model: "sonnet-4.5")

    assert persona.profile == profile
    assert persona.narrative =~ "Ana, 67 anos"
    assert persona.cannot == ["copiar e colar", "achar menu escondido"]
    assert persona.usage.output > 0

    [request] = Fake.seen(needle)
    prompt = Enum.map_join(request.messages, "\n", & &1.content)
    assert prompt =~ Profile.describe(profile)
    assert prompt =~ @product
    assert request.tools == []
    assert request.model == "sonnet-4.5"
  end

  test "an answer with no json is unreadable and keeps the raw text", %{profile: profile} do
    {:ok, needle} = Fake.start(script: [answer("Não sei responder isso.")])

    assert Persona.build(profile, @product, needle: needle, model: "sonnet-4.5") ==
             {:error, {:unreadable, :persona, "Não sei responder isso."}}
  end

  test "a provider failure is reported as such", %{profile: profile} do
    {:ok, needle} = Fake.start(script: [])

    assert Persona.build(profile, @product, needle: needle, model: "sonnet-4.5") ==
             {:error, {:provider, :script_exhausted}}
  end
end
