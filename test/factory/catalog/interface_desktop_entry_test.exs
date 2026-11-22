defmodule Factory.Catalog.InterfaceDesktopEntryTest do
  @moduledoc """
  Guard of the `interface-desktop` canary (FAB-707.38): an animal shelter front desk app in Python
  and tkinter whose register window is a stub, and hidden checks that read the source with `ast`
  (minimum size, weights, shortcuts, close prompt, ttk, theme colours). The canary measures
  something only if every hidden criterion fails on the seed as shipped, and `shortcuts` reads a
  sequence built from the platform modifier as well as a literal one (FAB-707.38).
  """

  use ExUnit.Case, async: true

  @canary Path.expand("../../../priv/canaries/interface-desktop", __DIR__)

  test "the canary has the shape of the other builder canaries" do
    spec = @canary |> Path.join("canary.json") |> File.read!() |> Jason.decode!()

    assert spec["stack"] == ["interface-desktop"]
    assert length(spec["visible"]) in 1..2
    assert length(spec["hidden"]) in 6..10
    assert File.regular?(Path.join(@canary, "hidden/_canary/check.py"))

    for area <- spec["areas"], do: assert(File.regular?(Path.join([@canary, "seed", area])), area)
  end

  @tag :tmp_dir
  test "the visible checks pass on the seed and every hidden check fails on it", %{tmp_dir: tmp} do
    python = System.find_executable("python") || flunk("python is not on the PATH")
    spec = @canary |> Path.join("canary.json") |> File.read!() |> Jason.decode!()
    File.cp_r!(Path.join(@canary, "seed"), tmp)
    File.cp_r!(Path.join(@canary, "hidden"), tmp)

    for %{"command" => "python " <> args, "text" => text} <- spec["visible"] do
      {out, code} = System.cmd(python, String.split(args), cd: tmp, stderr_to_stdout: true)
      assert code == 0, "visible check fails on the seed: #{text}\n#{out}"
    end

    for %{"command" => "python " <> args, "text" => text} <- spec["hidden"] do
      {out, code} = System.cmd(python, String.split(args), cd: tmp, stderr_to_stdout: true)
      assert code != 0, "hidden check passes on the seed, so it measures nothing: #{text}\n#{out}"
    end
  end

  # One `shelter/register.py` per case, with an Entry to get past the guard at the top of check.py.
  defp shortcuts(tmp, name, body) do
    python = System.find_executable("python") || flunk("python is not on the PATH")
    dir = Path.join(tmp, name)
    File.mkdir_p!(Path.join(dir, "shelter"))
    File.cp_r!(Path.join(@canary, "hidden"), dir)

    File.write!(
      Path.join(dir, "shelter/register.py"),
      "from tkinter import ttk\nttk.Entry(None)\n" <> body
    )

    System.cmd(python, ["_canary/check.py", "shortcuts"], cd: dir, stderr_to_stdout: true)
  end

  @passing [
    literal: """
    win.bind("<Control-s>", save)
    win.bind("<Control-w>", close)
    """,
    f_string: """
    import sys
    mod = "Command" if sys.platform == "darwin" else "Control"
    win.bind(f"<{mod}-s>", save)
    win.bind(f"<{mod}-w>", close)
    """,
    loop_over_tuple: """
    for seq in ("<Control-s>", "<Command-s>"):
        win.bind(seq, save)
    for seq, fn in (("<Control-w>", close), ("<Command-w>", close)):
        win.bind_all(seq, fn)
    """,
    concat_percent_format: """
    MOD = platform_modifier()
    win.bind("<" + MOD + "-s>", save)
    win.bind("<%s-w>" % MOD, close)
    win.bind_class("Toplevel", "<{}-q>".format(MOD), close)
    """,
    # A loop over a name anywhere in the file once sent the name resolution into endless recursion.
    loop_over_a_name: """
    FIELDS = ("name", "phone")
    for field in FIELDS:
        ttk.Label(win, text=field)
    mod = "Command" if sys.platform == "darwin" else "Control"
    for seq in (f"<{mod}-s>",):
        win.bind(seq, save)
    win.bind(f"<{mod}-w>", close)
    """,
    escape_closes: """
    win.bind("<Control-s>", save)
    win.bind("<Escape>", close)
    """
  ]

  @tag :tmp_dir
  test "shortcuts passes on a literal sequence, one built from the platform modifier, a loop and Esc",
       %{tmp_dir: tmp} do
    for {name, body} <- @passing do
      {out, code} = shortcuts(tmp, Atom.to_string(name), body)
      assert code == 0, "#{name}: #{out}"
    end
  end

  @tag :tmp_dir
  test "shortcuts fails without Save and lists the sequences it found", %{tmp_dir: tmp} do
    body = """
    mod = "Control"
    win.bind("<Escape>", close)
    win.bind(f"<{mod}-q>", close)
    """

    {out, code} = shortcuts(tmp, "no_save", body)
    assert code == 1
    assert out =~ "Save is not bound"
    assert out =~ "<Escape>"
    assert out =~ "<Control-q>"
  end

  @tag :tmp_dir
  test "shortcuts fails with Save bound and no close from the keyboard", %{tmp_dir: tmp} do
    body = """
    win.bind("<Control-s>", save)
    win.bind("<Return>", save)
    """

    {out, code} = shortcuts(tmp, "no_close", body)
    assert code == 1
    assert out =~ "closes from the keyboard"
    assert out =~ "<Return>"
  end
end
