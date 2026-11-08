defmodule Clinic.Appointments do
  @moduledoc "Reads and writes for the reception desk."

  import Ecto.Query

  alias Clinic.Appointment
  alias Clinic.Repo

  @doc "Books an appointment from the desk form."
  def book(attrs) do
    %Appointment{}
    |> Appointment.changeset(attrs)
    |> Repo.insert()
  end

  @doc "Every appointment, by start time."
  def list_appointments do
    Appointment
    |> order_by([a], asc: a.starts_at)
    |> Repo.all()
  end

  @doc "Cancels an appointment."
  def cancel(%Appointment{} = appointment) do
    appointment
    |> Ecto.Changeset.change(status: "cancelled")
    |> Repo.update()
  end

  @doc "Counts a reminder sent to the patient."
  def remind(%Appointment{id: id}) do
    Repo.update_all(from(a in Appointment, where: a.id == ^id), inc: [reminders_sent: 1])
  end
end
