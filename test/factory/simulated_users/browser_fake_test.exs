defmodule Factory.SimulatedUsers.Browser.FakeTest do
  @moduledoc "The scripted browser double of the simulated users (FAB-705.4)."

  use ExUnit.Case, async: true

  alias Factory.SimulatedUsers.Browser.Fake

  @screens %{
    "/" => %{snapshot: ~s(link "Entrar"), on: %{{"click", "Entrar"} => "/login"}},
    "/login" => %{snapshot: ~s(textbox "E-mail"), on: %{}}
  }

  test "a known action changes the screen, an unknown one is an error, close is recorded" do
    {:ok, fake} = Fake.start(screens: @screens)
    {:ok, handle} = Fake.open(fake: fake)

    assert Fake.goto(handle, "/") == :ok
    assert Fake.snapshot(handle) == {:ok, ~s(link "Entrar")}
    refute Fake.satisfied?(handle, "/login")

    assert {:error, _} = Fake.act(handle, %{"kind" => "click", "name" => "Sair"})
    assert Fake.snapshot(handle) == {:ok, ~s(link "Entrar")}

    assert Fake.act(handle, %{"kind" => "click", "role" => "link", "name" => "Entrar"}) == :ok
    assert Fake.snapshot(handle) == {:ok, ~s(textbox "E-mail")}
    assert Fake.satisfied?(handle, "/login")

    assert Fake.close(handle) == :ok

    assert [:open, {:goto, "/"}, {:act, _}, {:act, _}, :close] = Fake.log(fake)
    refute Fake.open?(fake)
  end

  test "a path with no screen is an error" do
    {:ok, fake} = Fake.start(screens: @screens)
    {:ok, handle} = Fake.open(fake: fake)

    assert {:error, _} = Fake.goto(handle, "/nada")
    assert Fake.open?(fake)
  end
end
