defmodule Factory.Tools.RefusalTest do
  use ExUnit.Case, async: true

  alias Factory.Tools.Refusal

  test "install_busy: another install took the whole limit; ask again (R-U14)" do
    assert Refusal.message(:install_busy) ==
             "another install was running in this tree and took the whole limit; ask again"
  end

  describe "killed/1, the sentence of a command the machine killed at its limit" do
    test "an ordinary command: the limit applied, not the time it ran, and the narrower advice" do
      text =
        Refusal.killed(%{code: nil, duration_ms: 120_004, limit_ms: 120_000, reason: :timeout})

      assert text =~ "the machine killed"
      assert text =~ "120 s"
      refute text =~ "121 s"
      assert text =~ "run a narrower command"
      refute text =~ "kind: environment"
      refute text =~ "\n"
    end

    test "a dependency command: the limit, the cleaning, one retry at most, then the blocker" do
      text =
        Refusal.killed(%{
          code: nil,
          duration_ms: 600_123,
          limit_ms: 600_000,
          installer: true,
          reason: :timeout
        })

      assert text =~ "the machine killed the installer"
      assert text =~ "600 s"
      assert text =~ "removed before the next dependency command"
      assert text =~ "once at most"
      assert text =~ "blocker"
      assert text =~ "kind: environment"
      refute text =~ "narrower"
      refute text =~ "\n"
    end

    test "a limit that is not whole seconds keeps its fraction" do
      assert Refusal.killed(%{duration_ms: 1_512, limit_ms: 1_500, installer: true}) =~ "1.5 s"
    end

    test "without the limit (a result from before the field) it falls back to the time it ran" do
      assert Refusal.killed(%{duration_ms: 7_400, reason: :timeout}) =~ "after 7 s"
    end
  end
end
