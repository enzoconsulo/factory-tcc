defmodule Factory.Management.JsonTest do
  @moduledoc """
  FAB-404.9: every JSON the factory writes in `_management/` goes through
  `Factory.Management.Json.encode!/1`, which ends the text in a newline, so a formatter
  (Prettier) does not fail the project on a file the factory wrote. Readers do not change.
  """

  use ExUnit.Case, async: true

  alias Factory.Management.Json

  doctest Factory.Management.Json

  test "is the pretty Jason encoding plus a final newline, and decodes to the same term" do
    term = %{"phases" => [%{"id" => "P1", "depends_on" => []}], "quality" => nil}

    text = Json.encode!(term)

    assert text == Jason.encode!(term, pretty: true) <> "\n"
    assert String.ends_with?(text, "}\n")
    assert Jason.decode!(text) == term
  end
end
