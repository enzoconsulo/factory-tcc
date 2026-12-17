defmodule Factory.EventsTest do
  @moduledoc """
  The bus from the subscriber's side: each test emits the way a real caller would and checks
  what arrives through `Phoenix.PubSub`.
  """

  use ExUnit.Case, async: true

  alias Factory.Events

  describe "each turn emits an event with the cache breakdown" do
    test "dispatch_turn/2 carries the cache breakdown in measurements and identity in metadata" do
      :ok = Events.subscribe()
      id = System.unique_integer([:positive])

      Events.dispatch_turn(
        %{
          input_tokens: 120,
          cache_write_tokens: 4_000,
          cache_read_tokens: 56_000,
          output_tokens: 300,
          cost_usd: 0.0123
        },
        %{task_id: id, turn: 1}
      )

      assert_receive {:factory, [:factory, :dispatch, :turn], measurements,
                      %{task_id: ^id} = metadata}

      assert measurements.cache_write_tokens == 4_000
      assert measurements.cache_read_tokens == 56_000
      assert measurements.input_tokens == 120
      assert measurements.output_tokens == 300
      assert measurements.cost_usd == 0.0123

      assert metadata.task_id == id
      assert metadata.turn == 1
    end

    test "a cut dispatch still leaves its spend recorded: turns arrive without the stop event" do
      :ok = Events.subscribe()
      id = System.unique_integer([:positive])

      Events.dispatch_start(%{task_id: id, role: "builder", model: "haiku-4.5"})

      Events.dispatch_turn(
        %{
          input_tokens: 10,
          cache_write_tokens: 500,
          cache_read_tokens: 0,
          output_tokens: 5,
          cost_usd: 0.002
        },
        %{task_id: id, turn: 1}
      )

      Events.dispatch_turn(
        %{
          input_tokens: 10,
          cache_write_tokens: 0,
          cache_read_tokens: 500,
          output_tokens: 5,
          cost_usd: 0.0004
        },
        %{task_id: id, turn: 2}
      )

      # The process "dies" here without ever calling dispatch_stop/1.

      assert_receive {:factory, [:factory, :dispatch, :start], _measurements, %{task_id: ^id}}

      assert_receive {:factory, [:factory, :dispatch, :turn], _measurements1,
                      %{task_id: ^id, turn: 1}}

      assert_receive {:factory, [:factory, :dispatch, :turn], _measurements2,
                      %{task_id: ^id, turn: 2}}

      refute_receive {:factory, [:factory, :dispatch, :stop], _, %{task_id: ^id}}, 50
    end
  end

  describe "task transition and quota hit emit their own events" do
    test "task_transition/1 emits [:factory, :task, :transition]" do
      :ok = Events.subscribe()
      id = System.unique_integer([:positive])

      Events.task_transition(%{task_id: id, from: :ready, to: :in_progress})

      assert_receive {:factory, [:factory, :task, :transition], _measurements,
                      %{task_id: ^id, from: :ready, to: :in_progress}}
    end

    test "quota_hit/1 and quota_rearm/0 are DIFFERENT events" do
      :ok = Events.subscribe()

      at = DateTime.add(~U[2026-09-05 20:30:00Z], System.unique_integer([:positive]))
      Events.quota_hit(%{reopens_at: at})
      Events.quota_rearm()

      assert_receive {:factory, [:factory, :quota, :hit], _measurements, %{reopens_at: ^at}}

      assert_receive {:factory, [:factory, :quota, :rearm], _measurements, _metadata}
      refute_receive {:factory, [:factory, :quota, :hit], _, %{reopens_at: ^at}}
    end
  end

  describe "a subscriber receives events in emission order" do
    test "five events from different families arrive in the order they were emitted" do
      :ok = Events.subscribe()
      id = System.unique_integer([:positive])

      Events.dispatch_start(%{task_id: id, role: "builder", model: "haiku-4.5"})

      Events.dispatch_turn(
        %{
          input_tokens: 1,
          cache_write_tokens: 0,
          cache_read_tokens: 0,
          output_tokens: 1,
          cost_usd: 0.0
        },
        %{task_id: id, turn: 1}
      )

      Events.task_transition(%{task_id: id, from: :in_progress, to: :in_testing})

      Events.dispatch_turn(
        %{
          input_tokens: 1,
          cache_write_tokens: 0,
          cache_read_tokens: 300,
          output_tokens: 1,
          cost_usd: 0.0
        },
        %{task_id: id, turn: 2}
      )

      Events.dispatch_stop(%{task_id: id, outcome: :end_turn, turns: 2, spent_usd: 0.0022})

      expected = [
        [:factory, :dispatch, :start],
        [:factory, :dispatch, :turn],
        [:factory, :task, :transition],
        [:factory, :dispatch, :turn],
        [:factory, :dispatch, :stop]
      ]

      received =
        for _event <- expected do
          assert_receive {:factory, name, _measurements, %{task_id: ^id}}, 500
          name
        end

      assert received == expected
    end
  end

  describe "subscribe/0" do
    test "only subscribers receive events" do
      Events.dispatch_start(%{task_id: 999, role: "builder", model: "haiku-4.5"})
      refute_receive {:factory, _name, _measurements, _metadata}, 50
    end
  end
end
