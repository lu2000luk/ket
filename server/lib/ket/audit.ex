defmodule Ket.Audit do
  @moduledoc """
  Audit entries (01 §4.6). `Ket.Ops` writes one per write Op, in the Op's transaction; callers redact secrets
  before they reach `changes`.
  """
  use Boundary, deps: [Ket.ID, Ket.Repo, Ket.Types.JSON], exports: []

  import Ecto.Query, only: [from: 2, where: 3]

  alias Ket.Audit.Entry
  alias Ket.Repo.Page

  @spec record(map()) :: {:ok, struct()} | {:error, Ecto.Changeset.t()}
  def record(attrs), do: Ket.Repo.insert(Entry.changeset(%Entry{}, attrs))

  @doc """
  At most `limit` audit rows of `org_id`, newest first (by `inserted_at`, then id: UUIDv7 ids of one millisecond
  do not sort by time). Filters: `env_id`, `ops` (op names), `resource_id`, `before` (only rows after this `aud_`
  id in that order; the caller checks it is one).
  """
  @spec recent(String.t(), keyword(), pos_integer()) :: [struct()]
  def recent(org_id, filters, limit) do
    q =
      from e in Entry,
        where: e.org_id == ^org_id,
        order_by: [desc: e.inserted_at, desc: e.id],
        limit: ^limit

    filters
    |> Enum.reject(&is_nil(elem(&1, 1)))
    |> Enum.reduce(q, fn
      {:env_id, v}, q -> where(q, [e], e.env_id == ^v)
      {:ops, v}, q -> where(q, [e], e.op in ^v)
      {:resource_id, v}, q -> where(q, [e], e.resource_id == ^v)
      {:before, v}, q -> before(q, v)
    end)
    |> Ket.Repo.all()
  end

  defp before(q, id) do
    case Ket.Repo.one(from e in Entry, where: e.id == ^id, select: e.inserted_at) do
      nil -> where(q, [e], false)
      t -> where(q, [e], e.inserted_at < ^t or (e.inserted_at == ^t and e.id < ^id))
    end
  end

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

  @doc """
  Retention (06 §5.5.2 `PurgeAppData`): deletes at most `limit` entries inserted before `before`, of one env
  (`{:env, env_id}`) or of every env but `ids` plus the org-level ones (`{:except, ids}`). Returns the count.
  """
  @spec purge({:env, String.t()} | {:except, [String.t()]}, DateTime.t(), pos_integer()) ::
          non_neg_integer()
  def purge(scope, before, limit) do
    q = from(e in Entry, where: e.inserted_at < ^before, select: e.id, limit: ^limit)

    q =
      case scope do
        {:env, env_id} -> where(q, [e], e.env_id == ^env_id)
        {:except, []} -> q
        {:except, ids} -> where(q, [e], is_nil(e.env_id) or e.env_id not in ^ids)
      end

    case Ket.Repo.all(q) do
      [] ->
        0

      ids ->
        {n, _} = Ket.Repo.delete_all(from(e in Entry, where: e.id in ^ids))
        n
    end
  end
end
