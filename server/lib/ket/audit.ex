defmodule Ket.Audit do
  @moduledoc """
  Audit entries (01 §4.6). `Ket.Ops` writes one per write Op, in the Op's transaction; callers redact secrets
  before they reach `changes`.
  """
  use Boundary, deps: [Ket.ID, Ket.Repo, Ket.Types.JSON], exports: []

  import Ecto.Query, only: [from: 2]

  alias Ket.Audit.Entry
  alias Ket.Repo.Page

  @spec record(map()) :: {:ok, struct()} | {:error, Ecto.Changeset.t()}
  def record(attrs), do: Ket.Repo.insert(Entry.changeset(%Entry{}, attrs))

  @doc """
  The audit entries of `org_id` made with one of `key_ids` (`key_id`) or about one of them (resource `keys`), newest
  first, `limit`/`after` paged (`Ket.Repo.Page`). `keys.audit` (#146).
  """
  @spec by_keys(String.t(), [String.t()], pos_integer() | nil, String.t() | nil) ::
          {:ok, {[struct()], String.t() | nil}} | {:error, term()}
  def by_keys(org_id, key_ids, limit, cursor) do
    q =
      from(e in Entry,
        where:
          e.org_id == ^org_id and
            (e.key_id in ^key_ids or (e.resource_type == "keys" and e.resource_id in ^key_ids))
      )

    Page.query(q, [desc: :inserted_at, desc: :id], limit, cursor)
  end
end
