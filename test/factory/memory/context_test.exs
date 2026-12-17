defmodule Factory.Memory.ContextTest do
  @moduledoc """
  The block goes AFTER the prefix without changing its bytes, every chunk cites its source, the
  8-chunk and byte limits hold, and empty retrieval yields a normal dispatch (no block).
  """

  use ExUnit.Case, async: true

  alias Factory.Memory.Chunk
  alias Factory.Memory.Context
  alias Factory.Prompt.Prefix

  defp chunk(source, body), do: %Chunk{source: source, body: body}

  # Large enough to exceed the minimum cacheable size so the "short prefix" warning stays out
  # of the way.
  defp prefix_parts do
    [
      tools: "read, write, edit",
      doctrine: String.duplicate("doctrine of the builder role. ", 100),
      index: "# MAP\n- `lib/factory.ex`",
      task: "T-046: build the context block"
    ]
  end

  describe "memoized/4" do
    test "runs the builder once per task, attempt and term; forget/1 and a new attempt rebuild" do
      id = System.unique_integer([:positive])
      calls = :counters.new(1, [])

      build = fn ->
        :counters.add(calls, 1, 1)
        "block #{:counters.get(calls, 1)}"
      end

      assert Context.memoized(id, 0, "term", build) == "block 1"
      assert Context.memoized(id, 0, "term", build) == "block 1"
      assert Context.memoized(id, 1, "term", build) == "block 2"
      assert Context.memoized(id, 1, "other", build) == "block 3"

      Context.forget(id)
      assert Context.memoized(id, 1, "other", build) == "block 4"
      Context.forget(id)
    end
  end

  describe "append/2 — the block goes AFTER the prefix, without changing its bytes" do
    test "the final text starts with the exact prefix bytes, followed by the block" do
      prefix = Prefix.build("opus-5", prefix_parts())
      block = Context.format([chunk("_management/DECISIONS.md#6.2", "the database is the truth")])

      final = Context.append(prefix, block)

      assert String.starts_with?(final, prefix.text)
      assert final == prefix.text <> "\n\n" <> block
    end

    test "building the same prefix again yields identical bytes, with or without a block" do
      parts = prefix_parts()

      first = Prefix.build("opus-5", parts)
      _ = Context.append(first, Context.format([chunk("a#s", "any body")]))
      second = Prefix.build("opus-5", parts)

      assert first.text == second.text
      assert first.cache_breakpoints == second.cache_breakpoints
    end

    test "empty retrieval yields a normal dispatch: append returns the prefix untouched" do
      prefix = Prefix.build("opus-5", prefix_parts())

      final = Context.append(prefix, Context.format([]))

      assert final == prefix.text
    end
  end

  describe "format/1 — every chunk cites its source" do
    test "each chunk's source appears in the block next to its body" do
      block =
        Context.format([
          chunk(
            "_management/DECISIONS.md#6.2 — the database is the truth",
            "decision recorded here."
          ),
          chunk("_management/tasks/T-030.md#Notes", "another decision, another reason.")
        ])

      assert block =~ "_management/DECISIONS.md#6.2 — the database is the truth"
      assert block =~ "decision recorded here."
      assert block =~ "_management/tasks/T-030.md#Notes"
      assert block =~ "another decision, another reason."
    end
  end

  describe "format/1 — empty retrieval" do
    test "an empty list returns nil, not an empty block" do
      assert Context.format([]) == nil
    end
  end

  describe "format/1 — 8-chunk cap" do
    test "with more than 8 chunks only the first 8 (most relevant) are included" do
      chunks = for index <- 1..12, do: chunk("source##{index}", "body #{index}")

      block = Context.format(chunks)

      for index <- 1..8, do: assert(block =~ "source##{index}")
      for index <- 9..12, do: refute(block =~ "source##{index}")
    end
  end

  describe "format/1 — byte limit" do
    test "chunks that would exceed the byte limit are left out" do
      big = String.duplicate("x", 5_000)
      chunks = for index <- 1..8, do: chunk("source##{index}", big)

      block = Context.format(chunks)

      assert byte_size(block) <= Context.max_bytes()
      refute block =~ "source#8"
    end

    test "the first (most relevant) chunk is always included, even if it alone exceeds the limit" do
      huge = String.duplicate("y", Context.max_bytes() * 2)

      block = Context.format([chunk("source#1", huge)])

      assert block =~ "source#1"
    end
  end

  describe "build/3 — injectable search" do
    test "uses opts[:searcher] instead of Factory.Memory.Search.search/2, with project_id and term" do
      searcher = fn project_id, term ->
        send(self(), {:called, project_id, term})
        [chunk("source#1", "body found for #{term}")]
      end

      block = Context.build(7, "tool confinement", searcher: searcher)

      assert_received {:called, 7, "tool confinement"}
      assert block =~ "body found for tool confinement"
      assert block =~ "source#1"
    end

    test "a search with no result yields nil, not an empty block" do
      searcher = fn _project_id, _term -> [] end

      assert Context.build(7, "term without chunk", searcher: searcher) == nil
    end

    test "accepts {:ok, list} from the searcher, besides a bare list" do
      searcher = fn _project_id, _term ->
        {:ok, [chunk("source#1", "body via {:ok, list}")]}
      end

      block = Context.build(7, "any term", searcher: searcher)

      assert block =~ "body via {:ok, list}"
    end
  end

  describe "build/3 — memory being down does not break the dispatch" do
    import ExUnit.CaptureLog

    test "a searcher returning {:error, reason} yields nil without raising" do
      searcher = fn _project_id, _term ->
        {:error, {:query_embedding, :econnrefused}}
      end

      {result, log} = with_log(fn -> Context.build(7, "any term", searcher: searcher) end)

      assert result == nil
      assert log =~ "econnrefused"
    end

    test "keeps working as before: empty list yields nil, a list with chunks yields a block" do
      empty = fn _project_id, _term -> [] end
      with_chunks = fn _project_id, _term -> [chunk("source#1", "normal body")] end

      assert Context.build(7, "term", searcher: empty) == nil
      assert Context.build(7, "term", searcher: with_chunks) =~ "normal body"
    end
  end
end
