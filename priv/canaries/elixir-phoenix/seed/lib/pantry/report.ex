defmodule Pantry.Report do
  @moduledoc "The stock CSV the volunteers print."

  @doc "Writes `stock.csv` into `dir` and returns its path."
  def export_csv(items, dir \\ Application.get_env(:pantry, :report_dir, "reports")) do
    File.mkdir_p!(dir)
    path = Path.join(dir, "stock.csv")

    rows = Enum.map(items, fn i -> "#{i.name},#{i.qty},#{i.expires_on}" end)
    File.write!(path, Enum.join(["name,qty,expires_on" | rows], "\n") <> "\n")
    {:ok, path}
  end
end
