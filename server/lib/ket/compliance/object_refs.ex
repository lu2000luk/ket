defmodule Ket.Compliance.ObjectRefs do
  @moduledoc """
  ClickHouse `object_refs` (06 §2.12.1): one row per stored object (attachments, crash dumps, feedback media,
  replay segments, exports) with its `retention_days`, so `Ket.Compliance.Jobs.PurgeObjects` finds expired keys and
  DSR erasure finds a subject's objects. Writers call `insert/2` after the object is stored, stamping
  `retention_days` from `Ket.Compliance.Retention` (kind `attachments`, `feedback_media`, `replay`). A ref outlives
  its object by 7 days (the table TTL) so a failed purge is retried.

  Every function takes `conn` (default `:write`).
  """
  alias Ket.Error

  @columns ~w(env_id kind ts key size owner_id user_id app_user_id anonymous_id encrypted_kid retention_days)
  @types [
    "UUID",
    "LowCardinality(String)",
    "DateTime64(3, 'UTC')",
    "String",
    "UInt64",
    "UUID",
    "UUID",
    "String",
    "String",
    "LowCardinality(String)",
    "UInt16"
  ]
  @zero <<0::128>>
  @batch 1_000

  @type ref :: %{
          required(:env_id) => String.t(),
          required(:kind) => String.t(),
          required(:ts) => DateTime.t(),
          required(:key) => String.t(),
          required(:retention_days) => non_neg_integer(),
          optional(:size) => non_neg_integer(),
          optional(:owner_id) => <<_::128>> | nil,
          optional(:user_id) => <<_::128>> | nil,
          optional(:app_user_id) => String.t() | nil,
          optional(:anonymous_id) => String.t() | nil,
          optional(:encrypted_kid) => String.t() | nil
        }

  @doc "Inserts refs (`env_id` an `env_` id, ids as 16-byte binaries)."
  @spec insert([ref()], keyword()) :: :ok | {:error, Error.t()}
  def insert([], _opts), do: :ok

  def insert(refs, opts) do
    rows = Enum.map(refs, &row/1)

    case Ket.Analytics.insert_encoded("object_refs", Ket.Analytics.encode(rows, @types),
           columns: @columns,
           conn: conn(opts)
         ) do
      :ok -> :ok
      {:error, _} -> unavailable()
    end
  end

  @optional %{
    size: 0,
    owner_id: @zero,
    user_id: @zero,
    app_user_id: "",
    anonymous_id: "",
    encrypted_kid: ""
  }

  defp row(r) do
    o =
      Map.merge(
        @optional,
        for({k, v} <- Map.take(r, Map.keys(@optional)), v != nil, into: %{}, do: {k, v})
      )

    [env_bin(r.env_id), r.kind, r.ts, r.key, o.size, o.owner_id, o.user_id] ++
      [o.app_user_id, o.anonymous_id, o.encrypted_kid, min(r.retention_days, 0xFFFF)]
  end

  @doc """
  Deletes the objects of every ref past its own `retention_days` at `opts[:now]` (unix seconds, default now), in
  keyset batches of 1,000; the refs stay until their TTL. A failed object delete stops the run (`unavailable`, the
  next run retries: deletes are idempotent). Returns the number of objects deleted.
  """
  @spec purge_expired(keyword()) :: {:ok, non_neg_integer()} | {:error, Error.t()}
  def purge_expired(opts \\ []) do
    now = opts[:now] || System.os_time(:second)

    sql = """
    SELECT toString(env_id), kind, toUnixTimestamp64Milli(ts), key FROM object_refs
    WHERE toDateTime(ts) + toIntervalDay(retention_days) < toDateTime({now:Int64}, 'UTC')
      AND (env_id, kind, ts, key) > (toUUID({e:String}), {k:String}, fromUnixTimestamp64Milli({t:Int64}, 'UTC'), {key:String})
    ORDER BY env_id, kind, ts, key
    LIMIT #{@batch}
    """

    start = %{"now" => now, "e" => Ecto.UUID.cast!(@zero), "k" => "", "t" => 0, "key" => ""}

    drain(opts, sql, start, 0, fn [e, k, t, key] ->
      %{"now" => now, "e" => e, "k" => k, "t" => t, "key" => key}
    end)
  end

  @doc """
  Shortened policy (`ApplyRetention`): deletes the objects of `env_id`'s refs of `kinds` older than `cutoff` (unix
  seconds), then those refs, in batches of 1,000. Returns the number of objects deleted.
  """
  @spec purge_before(String.t(), [String.t()], integer(), keyword()) ::
          {:ok, non_neg_integer()} | {:error, Error.t()}
  def purge_before(env_id, kinds, cutoff, opts \\ []) do
    env = Ecto.UUID.cast!(env_bin(env_id))

    sql = """
    SELECT toUnixTimestamp64Milli(ts), key FROM object_refs
    WHERE env_id = {env:UUID} AND kind IN {kinds:Array(String)} AND ts < toDateTime({cutoff:Int64}, 'UTC')
      AND (ts, key) > (fromUnixTimestamp64Milli({t:Int64}, 'UTC'), {key:String})
    ORDER BY ts, key
    LIMIT #{@batch}
    """

    base = %{"env" => env, "kinds" => kinds, "cutoff" => cutoff}

    drain(
      Keyword.put(opts, :drop_refs, env),
      sql,
      Map.merge(base, %{"t" => 0, "key" => ""}),
      0,
      fn [t, key] -> Map.merge(base, %{"t" => t, "key" => key}) end
    )
  end

  defp drain(opts, sql, params, acc, next) do
    with {:ok, rows} <- query(opts, sql, params),
         keys = Enum.map(rows, &List.last/1),
         :ok <- delete_objects(keys),
         :ok <- drop_refs(opts, keys) do
      if length(rows) == @batch,
        do: drain(opts, sql, next.(List.last(rows)), acc + length(keys), next),
        else: {:ok, acc + length(keys)}
    end
  end

  # a failed object delete keeps every ref (the only record of its key); an invalid key can never be deleted, so
  # it is skipped (its ref goes) instead of blocking every later batch
  defp delete_objects(keys) do
    case Enum.reject(keys, &(Ket.Storage.delete(&1) in [:ok, {:error, :invalid_key}])) do
      [] -> :ok
      failed -> {:error, Error.new(:unavailable, "#{length(failed)} objects not deleted")}
    end
  end

  defp drop_refs(opts, keys) do
    case {opts[:drop_refs], keys} do
      {nil, _} ->
        :ok

      {_, []} ->
        :ok

      {env, keys} ->
        write(
          opts,
          "DELETE FROM object_refs WHERE env_id = {env:UUID} AND key IN {keys:Array(String)}",
          %{"env" => env, "keys" => keys}
        )
    end
  end

  defp query(opts, sql, params) do
    case Ket.Analytics.query({sql, params}, conn: conn(opts)) do
      {:ok, %{rows: rows}} -> {:ok, rows}
      {:error, _} -> unavailable()
    end
  catch
    :exit, _ -> unavailable()
  end

  defp write(opts, sql, params) do
    case Ket.Analytics.query({sql, params}, conn: conn(opts)) do
      {:ok, _} -> :ok
      {:error, _} -> unavailable()
    end
  catch
    :exit, _ -> unavailable()
  end

  defp unavailable, do: {:error, Error.new(:unavailable, "analytics store unavailable")}

  defp conn(opts),
    do:
      opts[:conn] || Application.get_env(:ket, Ket.Compliance.Retention, [])[:conn] ||
        :write

  defp env_bin(env_id) do
    {:ok, bin} = Ket.ID.decode(env_id, "env")
    bin
  end
end
