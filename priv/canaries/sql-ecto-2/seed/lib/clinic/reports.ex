defmodule Clinic.Reports do
  @moduledoc "The clinic manager's reports."

  alias Clinic.Appointment
  alias Clinic.Repo

  @doc "Appointments per doctor, over all time: `%{doctor_id => appointments}`."
  def appointments_per_doctor do
    Appointment
    |> Repo.all()
    |> Enum.group_by(& &1.doctor_id)
    |> Map.new(fn {doctor_id, rows} -> {doctor_id, length(rows)} end)
  end
end
