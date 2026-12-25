defmodule Ket.Compliance.Suppression do
  @moduledoc """
  Edge suppression of data subjects (06 §5.6.5): `subject_suppressions` rows keyed by
  `HMAC(pepper, "anon:" ‖ id)` / `HMAC(pepper, "app:" ‖ id)` (`Ket.Compliance.Subject.hash/3`).

    * `erasure_watermark` (an erase request): events with `ts ≤ watermark_ms` are dropped, so late or replayed data
      from before the erasure never lands again; expires 30 days after the request.
    * `object` / `restrict` (objection to processing, restriction): every new event is dropped until the request
      is canceled (withdrawn). As built (Milestone E): restrict drops at the edge like object (no new processing
      of the person's data), and `DSR.Store.restrict/2` is offered to every store.
    * `marketing_opt_out` (opt out of sale or sharing, 14 §14.1): the person's events are kept without the marketing
      purpose, like a Global Privacy Control request (`Ket.Compliance.Consent.deny_marketing/1`), whatever the SDK or
      `trust_sdk` said. `opted_out/2` tells audience syncs who to leave out (hashes of the `usr_` ids too).
    * `limit_sensitive` (limit the use of sensitive information): properties whose definition is tagged `special` or
      `sensitive` (06 §5.2) are dropped from the person's events, `set` and `set_once`.

  Per-node snapshot (ETS, owned by `Ket.Ingest.Tables`): `%{any?: boolean, pepper, entries: %{hash => %{kind =>
  watermark_ms}}, sensitive: [key]}` per env, 10 s TTL, cleared on every node by `{:suppression, env_id}` on `topic/0`
  after a change.
  When `any?` is false `filter/2` costs one map read; otherwise two HMACs per distinct id, cached per batch.
  An unreadable app DB keeps the last snapshot (an empty one when there is none, retried after 2 s).
  """
  import Ecto.Query, only: [from: 2]
  require Logger

  alias Ket.Compliance.{Consent, Subject}
  alias Ket.Repo

  defmodule Entry do
    @moduledoc false
    use Ecto.Schema

    @primary_key false
    schema "subject_suppressions" do
      field :env_id, Ket.ID.Type, prefix: "env", primary_key: true
      field :subject_hash, :binary, primary_key: true
      field :kind, :string, primary_key: true
      field :watermark_ms, :integer
      field :expires_at, :utc_datetime_usec
      field :dsr_id, Ket.ID.Type, prefix: "dsr"
      field :inserted_at, :utc_datetime_usec
    end

    @doc false
    def __dsr_exempt__,
      do:
        "keyed hashes only (HMAC under a pepper stored nowhere); watermarks expire after 30 days"

    @doc false
    def __data_classes__, do: %{subject_hash: [:identifier]}
  end

  @table :ket_compliance_suppression
  @topic "compliance:suppression"
  @ttl_ms 10_000
  @fail_ttl_ms 2_000
  @watermark_days 30
  @sensitive_tags ~w(special sensitive)

  @doc "The PubSub topic of suppression changes (`{:suppression, env_id}`)."
  def topic, do: @topic

  @doc false
  def create,
    do: :ets.new(@table, [:set, :public, :named_table, read_concurrency: true])

  @doc """
  Records suppressions for every id of `subject`: `kind` `:erasure_watermark` (with `watermark_ms`, expiring
  #{@watermark_days} days after it), `:object`, `:restrict`, `:marketing_opt_out` or `:limit_sensitive` (no
  expiry). A newer watermark replaces an older one.
  """
  @spec put(Subject.t(), atom(), String.t(), integer()) :: :ok
  def put(%Subject{} = s, kind, dsr_id, watermark_ms) do
    now = DateTime.utc_now()

    expires =
      if kind == :erasure_watermark,
        do:
          DateTime.add(
            DateTime.from_unix!(watermark_ms * 1000, :microsecond),
            @watermark_days,
            :day
          )

    rows =
      for h <- hashes(s, kind),
          do: %{
            env_id: s.env_id,
            subject_hash: h,
            kind: Atom.to_string(kind),
            watermark_ms: if(kind == :erasure_watermark, do: watermark_ms),
            expires_at: expires,
            dsr_id: dsr_id,
            inserted_at: now
          }

    if rows != [] do
      Repo.insert_all(Entry, rows,
        on_conflict: {:replace, [:watermark_ms, :expires_at, :dsr_id, :inserted_at]},
        conflict_target: [:env_id, :subject_hash, :kind]
      )
    end

    changed(s.env_id)
  end

  # an audience sync knows its members by `usr_` id only
  defp hashes(s, :marketing_opt_out),
    do: Subject.edge_hashes(s) ++ Enum.map(s.user_ids, &Subject.hash(s.env_id, "usr:", &1))

  defp hashes(s, _kind), do: Subject.edge_hashes(s)

  @doc "Withdraws the suppressions a request created (`dsr.cancel` of an object / restrict request)."
  @spec remove(String.t(), String.t()) :: non_neg_integer()
  def remove(env_id, dsr_id) do
    {n, _} = Repo.delete_all(from(e in Entry, where: e.env_id == ^env_id and e.dsr_id == ^dsr_id))
    changed(env_id)
    n
  end

  @doc "Deletes expired watermarks (`PurgeAppData`). Returns how many."
  @spec prune(DateTime.t()) :: non_neg_integer()
  def prune(now \\ DateTime.utc_now()) do
    {n, _} =
      Repo.delete_all(from(e in Entry, where: not is_nil(e.expires_at) and e.expires_at < ^now))

    n
  end

  @doc """
  The edge check (06 §5.6.5) over normalized event tuples (`Ket.Ingest`: element 1 `ts` ms, 2 anonymous id, 3 app
  user id): returns the kept events (rewritten for a marketing opt-out or a limit on sensitive properties) and how
  many were dropped.
  """
  @spec filter([tuple()], String.t()) :: {[tuple()], non_neg_integer()}
  def filter(events, env_id) do
    case snapshot(env_id) do
      %{any?: false} ->
        {events, 0}

      snap ->
        {kept, _cache} =
          Enum.flat_map_reduce(events, %{}, fn ev, cache ->
            {kinds, cache} =
              lookup_cached(snap, [{"anon:", elem(ev, 2)}, {"app:", elem(ev, 3)}], cache)

            {if(dropped?(kinds, elem(ev, 1)), do: [], else: [rewrite(ev, kinds, snap)]), cache}
          end)

        {kept, length(events) - length(kept)}
    end
  end

  @doc """
  Whether data of `ts_ms` from these ids (`anonymous_id`, `app_user_id`, either may be nil) must be dropped
  (crash and feedback payloads).
  """
  @spec drop?(String.t(), integer(), String.t() | nil, String.t() | nil) :: boolean()
  def drop?(env_id, ts_ms, anonymous_id, app_user_id) do
    case snapshot(env_id) do
      %{any?: false} ->
        false

      snap ->
        {kinds, _} = lookup_cached(snap, [{"anon:", anonymous_id}, {"app:", app_user_id}], %{})
        dropped?(kinds, ts_ms)
    end
  end

  # the kinds of any of the ids, merged (the latest watermark wins)
  defp lookup_cached(snap, ids, cache) do
    Enum.reduce(ids, {%{}, cache}, fn
      {_, id}, acc when id in [nil, ""] ->
        acc

      {prefix, id}, {kinds, cache} ->
        {found, cache} =
          case cache do
            %{{^prefix, ^id} => e} ->
              {e, cache}

            _ ->
              h = :crypto.mac(:hmac, :sha256, snap.pepper, [prefix, id])
              e = Map.get(snap.entries, h, %{})
              {e, Map.put(cache, {prefix, id}, e)}
          end

        {Map.merge(kinds, found, fn _k, a, b -> max(a || 0, b || 0) end), cache}
    end)
  end

  defp dropped?(kinds, _ts) when is_map_key(kinds, "object") or is_map_key(kinds, "restrict"),
    do: true

  defp dropped?(%{"erasure_watermark" => w}, ts) when is_integer(ts) and is_integer(w),
    do: ts <= w

  defp dropped?(_, _), do: false

  defp rewrite(ev, kinds, _snap) when kinds == %{}, do: ev

  defp rewrite(ev, kinds, snap) do
    ev = if kinds["limit_sensitive"], do: drop_keys(ev, snap.sensitive), else: ev
    if kinds["marketing_opt_out"], do: Consent.deny_marketing(ev), else: ev
  end

  defp drop_keys(ev, []), do: ev

  defp drop_keys(ev, keys) do
    Enum.reduce([8, 9, 10], ev, fn i, ev ->
      with json when is_binary(json) <- elem(ev, i),
           %{} = map <- :json.decode(json),
           true <- Enum.any?(keys, &is_map_key(map, &1)) do
        put_elem(ev, i, map |> Map.drop(keys) |> :json.encode() |> IO.iodata_to_binary())
      else
        _ -> ev
      end
    end)
  end

  @doc "The `usr_` ids of `user_ids` that opted out of sale or sharing in `env_id` (audience syncs leave them out)."
  @spec opted_out(String.t(), [String.t()]) :: MapSet.t(String.t())
  def opted_out(env_id, user_ids) do
    snap = snapshot(env_id)

    for id <- user_ids,
        snap.any?,
        %{"marketing_opt_out" => _} <-
          [Map.get(snap.entries, :crypto.mac(:hmac, :sha256, snap.pepper, ["usr:", id]), %{})],
        into: MapSet.new(),
        do: id
  end

  @doc "The property keys of `env_id`'s project whose definition is tagged `special` or `sensitive` (06 §5.2)."
  @spec sensitive_keys(String.t()) :: [String.t()]
  def sensitive_keys(env_id) do
    case Ket.Tenancy.get_environment(env_id) do
      nil -> []
      env -> Ket.Events.tagged_properties(env.project_id, @sensitive_tags)
    end
  end

  @doc "The env's snapshot, cached per node."
  @spec snapshot(String.t()) :: map()
  def snapshot(env_id) do
    now = System.monotonic_time(:millisecond)

    case lookup(env_id) do
      {s, expires} when expires > now -> s
      stale -> load(env_id, now, stale)
    end
  end

  defp lookup(env_id) do
    case :ets.lookup(@table, env_id) do
      [{_, s, expires}] -> {s, expires}
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  defp load(env_id, now, stale) do
    wall = DateTime.utc_now()

    entries =
      Repo.all(
        from(e in Entry,
          where: e.env_id == ^env_id and (is_nil(e.expires_at) or e.expires_at > ^wall),
          select: {e.subject_hash, e.kind, e.watermark_ms}
        )
      )
      |> Enum.group_by(&elem(&1, 0), fn {_, kind, w} -> {kind, w || 0} end)
      |> Map.new(fn {h, kinds} -> {h, Map.new(kinds)} end)

    limited? = Enum.any?(entries, fn {_, kinds} -> is_map_key(kinds, "limit_sensitive") end)

    put(
      env_id,
      %{
        any?: entries != %{},
        pepper: Subject.pepper(env_id),
        entries: entries,
        sensitive: if(limited?, do: sensitive_keys(env_id), else: [])
      },
      now + @ttl_ms
    )
  rescue
    e ->
      Logger.warning("suppression snapshot of #{env_id} unavailable: #{Exception.message(e)}")

      s =
        case stale do
          {s, _} -> s
          nil -> %{any?: false, pepper: "", entries: %{}, sensitive: []}
        end

      put(env_id, s, now + @fail_ttl_ms)
  end

  defp put(env_id, s, expires) do
    :ets.insert(@table, {env_id, s, expires})
    s
  rescue
    ArgumentError -> s
  end

  @doc "Drops the cached snapshot of `env_id` on this node."
  @spec invalidate(String.t()) :: :ok
  def invalidate(env_id) do
    :ets.delete(@table, env_id)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "After the outermost commit: every node drops `env_id`'s snapshot."
  @spec changed(String.t()) :: :ok
  def changed(env_id) do
    Repo.after_commit(fn ->
      invalidate(env_id)
      Phoenix.PubSub.broadcast(Ket.PubSub, @topic, {:suppression, env_id})
    end)
  end
end
