defmodule Roster.Sheet do
  @moduledoc "The rota CSV the coordinator prints."

  @doc "Writes `rota.csv` into `dir` and returns its path."
  def export_csv(shifts, dir \ Application.get_env(:roster, :sheet_dir, "sheets")) do
    File.mkdir_p!(dir)
    path = Path.join(dir, "rota.csv")

    rows = Enum.map(shifts, fn s -> "#{s.volunteer},#{s.hours},#{s.date}" end)
    File.write!(path, Enum.join(["volunteer,hours,date" | rows], "\n") <> "\n")
    {:ok, path}
  end
end
