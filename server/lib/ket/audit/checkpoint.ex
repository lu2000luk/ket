defmodule Ket.Audit.Checkpoint do
  @moduledoc """
  Tamper evidence for the audit log (06 §5.9): one row per org and UTC day, `root = H(… H(H(prev_root ||
  H(e1)) || H(e2)) … || H(en))` with `H` = SHA-256 and `H(e)` the hash of the entry's canonical JSON
  (`canonical/1`: sorted keys, every column, `inserted_at` ISO 8601), entries of the day in `id` order, and
  `prev_root` the previous checkpoint's root (32 zero bytes for an org's first). A day without entries has
  `root = prev_root`. `verify/3` recomputes the days and reports any entry changed, added or removed after its
  checkpoint and any break of the chain. There is no per-insert chaining, so writers are never serialised.

  Note: a DSR redaction of `changes` (06 §5.9) after a day was checkpointed makes that day `mismatch`; the
  redaction's own audit row records why.
  """
  use Ecto.Schema

  import Ecto.Query

  alias Ket.Audit.Entry
  alias Ket.Repo

  @primary_key false
  schema "audit_checkpoints" do
    field :org_id, Ket.ID.Type, prefix: "org", primary_key: true
    field :day, :date, primary_key: true
    field :entry_count, :integer
    field :root_hash, :string
    field :prev_root_hash, :string
    field :inserted_at, :utc_datetime_usec
  end

  @type t :: %__MODULE__{}

  @genesis String.duplicate("0", 64)
  @max_days 400
  @fields ~w(id org_id project_id env_id actor_kind actor_id on_behalf_of key_id via op resource_type resource_id
    changes request_id ip user_agent inserted_at)a

  @doc "The canonical JSON of an entry (sorted keys at every level), the bytes its hash covers."
  @spec canonical(struct() | map()) :: String.t()
  def canonical(entry) do
    entry
    |> Map.take(@fields)
    |> Map.update(:inserted_at, nil, &DateTime.to_iso8601/1)
    |> sorted()
    |> Jason.encode!()
  end

  defp sorted(%{__struct__: _} = s), do: s

  defp sorted(map) when is_map(map) do
    map
    |> Enum.map(fn {k, v} -> {to_string(k), sorted(v)} end)
    |> Enum.sort()
    |> Jason.OrderedObject.new()
  end

  defp sorted(list) when is_list(list), do: Enum.map(list, &sorted/1)
  defp sorted(v), do: v

  @doc "The root over `entries` (in order) starting from `prev` (hex)."
  @spec root([map()], String.t()) :: String.t()
  def root(entries, prev) do
    entries
    |> Enum.reduce(Base.decode16!(prev, case: :lower), &step/2)
    |> Base.encode16(case: :lower)
  end

  @page 1000

  @doc """
  Folds `org_id`'s entries of `day` (UTC, `id` order) into the root from `prev`: `{entry_count, root}`. Reads
  #{@page} rows at a time (keyset on `id`), so a busy day is never whole in memory.
  """
  @spec fold(String.t(), Date.t(), String.t()) :: {non_neg_integer(), String.t()}
  def fold(org_id, day, prev) do
    {from, to} = bounds(day)

    q =
      from e in Entry,
        where: e.org_id == ^org_id and e.inserted_at >= ^from and e.inserted_at < ^to

    fold_pages(q, nil, 0, Base.decode16!(prev, case: :lower))
  end

  defp fold_pages(q, after_id, n, acc) do
    page = if after_id, do: where(q, [e], e.id > ^after_id), else: q
    es = Repo.all(from e in page, order_by: [asc: e.id], limit: @page)
    acc = Enum.reduce(es, acc, &step/2)
    n = n + length(es)

    if length(es) == @page,
      do: fold_pages(q, List.last(es).id, n, acc),
      else: {n, Base.encode16(acc, case: :lower)}
  end

  defp step(e, acc), do: :crypto.hash(:sha256, acc <> :crypto.hash(:sha256, canonical(e)))

  defp bounds(day),
    do:
      {DateTime.new!(day, ~T[00:00:00.000000]),
       DateTime.new!(Date.add(day, 1), ~T[00:00:00.000000])}

  @doc """
  Writes the missing checkpoints of `org_id` up to `through` (default yesterday, UTC): from the day after its last
  checkpoint, or the day of its first entry, at most #{@max_days} days per call. Returns the rows written.
  """
  @spec run(String.t(), Date.t()) :: [t()]
  def run(org_id, through \\ Date.add(Date.utc_today(), -1)) do
    last = last_checkpoint(org_id, nil)

    start =
      case last do
        %{day: d} -> Date.add(d, 1)
        nil -> first_day(org_id)
      end

    if start && Date.compare(start, through) != :gt do
      through = Enum.min([through, Date.add(start, @max_days - 1)], Date)
      prev = if last, do: last.root_hash, else: @genesis

      {rows, _} =
        Enum.map_reduce(Date.range(start, through), prev, fn day, prev ->
          {n, root} = fold(org_id, day, prev)
          row = %{org_id: org_id, day: day, entry_count: n, prev_root_hash: prev}
          row = Map.merge(row, %{root_hash: root, inserted_at: DateTime.utc_now()})
          {row, row.root_hash}
        end)

      Repo.insert_all(__MODULE__, rows, on_conflict: :nothing)
      Enum.map(rows, &struct(__MODULE__, &1))
    else
      []
    end
  end

  defp first_day(org_id) do
    case Repo.one(from e in Entry, where: e.org_id == ^org_id, select: min(e.inserted_at)) do
      nil -> nil
      %DateTime{} = t -> DateTime.to_date(t)
      %NaiveDateTime{} = t -> NaiveDateTime.to_date(t)
    end
  end

  # the latest checkpoint of the org before `day` (any day when nil)
  defp last_checkpoint(org_id, day) do
    q = from c in __MODULE__, where: c.org_id == ^org_id, order_by: [desc: c.day], limit: 1
    q = if day, do: where(q, [c], c.day < ^day), else: q
    Repo.one(q)
  end

  @doc "The checkpoints of `org_id` from `from` to `to` (inclusive), oldest first."
  @spec list(String.t(), Date.t(), Date.t()) :: [t()]
  def list(org_id, from, to) do
    Repo.all(
      from c in __MODULE__,
        where: c.org_id == ^org_id and c.day >= ^from and c.day <= ^to,
        order_by: [asc: c.day]
    )
  end

  @doc """
  Recomputes every day of `org_id` from `from` to `to`: `%{ok, days: [%{day, status, entry_count,
  checkpoint_count, root_hash, expected_root}]}`, status `ok`, `mismatch` (an entry was changed, added or
  removed), `chain_broken` (the checkpoint does not continue the previous one), `missing` (entries but no
  checkpoint) or `pending` (today or later: not checkpointed yet). Days without entries or checkpoint are left out.
  """
  @spec verify(String.t(), Date.t(), Date.t()) :: map()
  def verify(org_id, from, to) do
    cps = Map.new(list(org_id, from, to), &{&1.day, &1})
    before = last_checkpoint(org_id, from)
    today = Date.utc_today()

    {days, _} =
      Enum.map_reduce(Date.range(from, to), before && before.root_hash, fn day, prev_root ->
        cp = cps[day]
        {day_report(org_id, day, cp, prev_root, today), (cp && cp.root_hash) || prev_root}
      end)

    days = Enum.reject(days, &is_nil/1)
    %{ok: Enum.all?(days, &(&1.status in ["ok", "pending"])), days: days}
  end

  defp day_report(org_id, day, nil, _prev_root, today) do
    case fold(org_id, day, @genesis) do
      {0, _} ->
        nil

      {n, _} ->
        status = if Date.compare(day, today) == :lt, do: "missing", else: "pending"
        report(day, status, n, nil, nil)
    end
  end

  defp day_report(org_id, day, cp, prev_root, _today) do
    {n, expected} = fold(org_id, day, cp.prev_root_hash)

    status =
      cond do
        prev_root && cp.prev_root_hash != prev_root -> "chain_broken"
        prev_root == nil and cp.prev_root_hash != @genesis -> "chain_broken"
        expected != cp.root_hash or n != cp.entry_count -> "mismatch"
        true -> "ok"
      end

    report(day, status, n, cp, expected)
  end

  defp report(day, status, n, cp, expected) do
    %{
      day: Date.to_iso8601(day),
      status: status,
      entry_count: n,
      checkpoint_count: cp && cp.entry_count,
      root_hash: cp && cp.root_hash,
      expected_root: expected
    }
  end

  @doc "The orgs with audit entries (the daily job's work list)."
  @spec orgs() :: [String.t()]
  def orgs, do: Repo.all(from e in Entry, distinct: true, select: e.org_id)
end
