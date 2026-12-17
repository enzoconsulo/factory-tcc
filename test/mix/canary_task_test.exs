defmodule Mix.Tasks.Factory.CanaryTaskTest do
  @moduledoc "FAB-707.34: `--set` refuses the combinations it does not measure, before spending."

  use ExUnit.Case, async: true

  alias Mix.Tasks.Factory.Canary

  test "--set with --calibrate is refused with a sentence" do
    assert_raise Mix.Error, ~r/--set/, fn ->
      Canary.run(["a11y-wcag", "--set", "--calibrate"])
    end
  end
end
