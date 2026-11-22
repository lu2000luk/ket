defmodule Ket.Crashes.ProjectCounter do
  @moduledoc """
  Issue short numbers without sequences (`project_counters`, 06 §2.12.2): `take/2` reserves `n` consecutive numbers
  of a project under the counter row's lock (an `UPDATE`, inside the caller's transaction; on SQLite the write
  transaction is exclusive). Shown as `<PROJECT_SLUG>-<n>`.
  """
  use Ecto.Schema

  import Ecto.Query, only: [from: 2]

  alias Ket.Repo

  @primary_key {:project_id, Ket.ID.Type, prefix: "prj", autogenerate: false}

  schema "project_counters" do
    field :next_issue, :integer, default: 1
  end

  @doc "Reserves `n` short numbers of `project_id`: the list of them, ascending. Must run in a transaction."
  @spec take(String.t(), pos_integer()) :: [pos_integer()]
  def take(project_id, n) do
    Repo.insert_all(__MODULE__, [%{project_id: project_id, next_issue: 1}],
      on_conflict: :nothing,
      conflict_target: [:project_id]
    )

    q = from(c in __MODULE__, where: c.project_id == ^project_id)
    {1, _} = Repo.update_all(q, inc: [next_issue: n])
    next = Repo.one!(from(c in q, select: c.next_issue))
    Enum.to_list((next - n)..(next - 1)//1)
  end
end
