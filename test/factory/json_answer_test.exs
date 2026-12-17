defmodule Factory.JsonAnswerTest do
  use ExUnit.Case, async: true

  alias Factory.JsonAnswer

  @json ~s({"findings": ["a {brace} in a string"], "n": 1})

  test "bare JSON, with no fence and prose around it" do
    assert {:ok, %{"n" => 1}} =
             JsonAnswer.decode("I searched.\n" <> @json <> "\nDone.", "findings")
  end

  test "a fence followed by prose with braces" do
    text = "```json\n" <> @json <> "\n```\nSee {this} too."
    assert {:ok, %{"n" => 1}} = JsonAnswer.decode(text, "findings")
  end

  test "two fences: the last one that carries the key wins" do
    text = ~s(```json
{"findings": ["old"]}
```
fixed:
```json
) <> @json <> "
```
"
    assert {:ok, %{"n" => 1}} = JsonAnswer.decode(text, "findings")
  end

  test "no object with the key is :not_json" do
    assert {:error, :not_json} = JsonAnswer.decode("```json\n{\"other\": 1}\n```", "findings")
    assert {:error, :not_json} = JsonAnswer.decode("nothing", "findings")
  end
end
