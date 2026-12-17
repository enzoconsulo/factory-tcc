defmodule Gym.Members do
  @moduledoc "Reads and writes for the front desk."

  import Ecto.Query

  alias Gym.Checkin
  alias Gym.Member
  alias Gym.Repo

  @doc "Signs a member up from the desk form."
  def create_member(attrs) do
    %Member{}
    |> Member.changeset(attrs)
    |> Repo.insert()
  end

  @doc "Every member, by name."
  def list_members do
    Member
    |> order_by([m], asc: m.name)
    |> Repo.all()
  end

  @doc "Records a visit and counts it on the member."
  def check_in(%Member{} = member, at) do
    Repo.transaction(fn ->
      {:ok, checkin} =
        %Checkin{}
        |> Checkin.changeset(%{member_id: member.id, checked_in_at: at})
        |> Repo.insert()

      Repo.update_all(from(m in Member, where: m.id == ^member.id), inc: [visits_count: 1])
      checkin
    end)
  end
end
