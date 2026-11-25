defmodule Ket.Compliance.Records do
  @moduledoc """
  Reads the consent proof ledger, ClickHouse `consent_records` (06 §5.3.2, migration 0092): one row per `$consent`
  item the edge kept, newest first with keyset pagination. Every value is a bound parameter; the database name is
  checked against `@ident`. `FINAL` collapses a retried insert that is not merged yet.

  `opts`: `:conn` (default `:read`), `:database` (default `ket`), `:mask_pii` (true: `distinct_id`,
  `anonymous_id` and `app_user_id` become nil, for callers without `pii:read`, 06 §5.4.3; `user_id` is the derived
  UUID and stays).
  """

  alias Ket.Error

  @ident ~r/\A[A-Za-z_][A-Za-z0-9_]{0,62}\z/
  @max_limit 200

  @columns """
  toString(uuid), toUnixTimestamp64Milli(ts), toUnixTimestamp64Milli(received_at), toString(user_id), distinct_id,
  anonymous_id, app_user_id, toString(session_id), consent, purposes, policy_version, banner_version, source, gpc,
  tcf, region, mode
  """

  @purposes [
    analytics: 0x01,
    marketing: 0x02,
    personalization: 0x04,
    replay: 0x08,
    ai_logging: 0x10
  ]

  @doc """
  Records of `env_id`, newest `ts` first. `filters`: `from` / `to` (DateTime, `[from, to)` of `ts`), `user`
  (an app user id or anonymous id: matches `distinct_id`, `app_user_id` or `anonymous_id`), `source`, `region`,
  `limit` (1..200, default 50), `after` (the previous page's `next`). `{:ok, %{records: [...], next: cursor | nil}}`.
  """
  @spec list(String.t(), map(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def list(env_id, filters, opts \\ []) do
    limit = min(filters[:limit] || 50, @max_limit)

    with :ok <- user_filter(filters[:user], opts[:mask_pii]),
         {:ok, env} <- env_uuid(env_id),
         {:ok, db} <- database(opts),
         {:ok, cursor} <- cursor(filters[:after]) do
      {conds, params} = conditions(filters, cursor, %{"env" => env})
      where = Enum.join(["env_id = {env:UUID}" | conds], " AND ")

      sql = """
      SELECT #{String.trim(@columns)} FROM #{db}.consent_records FINAL WHERE #{where}
      ORDER BY ts DESC, uuid DESC LIMIT {limit:UInt32}
      """

      with {:ok, rows} <- query(opts, sql, Map.put(params, "limit", limit + 1)) do
        page = rows |> Enum.take(limit) |> Enum.map(&row(&1, opts[:mask_pii]))

        {:ok,
         %{records: page, next: if(length(rows) > limit, do: encode_cursor(List.last(page)))}}
      end
    end
  end

  defp conditions(filters, cursor, params) do
    {conds, params} =
      [
        {filters[:from], "ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC')", "from", &ms/1},
        {filters[:to], "ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC')", "to", &ms/1},
        {filters[:user],
         "(distinct_id = {user:String} OR app_user_id = {user:String} OR anonymous_id = {user:String})",
         "user", & &1},
        {filters[:source], "source = {source:String}", "source", & &1},
        {filters[:region], "region = {region:String}", "region", & &1}
      ]
      |> Enum.reject(fn {v, _, _, _} -> is_nil(v) end)
      |> Enum.reduce({[], params}, fn {v, clause, name, cast}, {cs, p} ->
        {[clause | cs], Map.put(p, name, cast.(v))}
      end)

    case cursor do
      nil ->
        {conds, params}

      {at, uuid} ->
        {["(ts, uuid) < (fromUnixTimestamp64Milli({c_ts:Int64}, 'UTC'), {c_id:UUID})" | conds],
         Map.merge(params, %{"c_ts" => at, "c_id" => uuid})}
    end
  end

  defp query(opts, sql, params) do
    case Ket.Analytics.query({sql, params}, conn: Keyword.get(opts, :conn, :read)) do
      {:ok, %{rows: rows}} -> {:ok, rows}
      {:error, e} -> {:error, Error.ch_unavailable(__MODULE__, e)}
    end
  catch
    :exit, e -> {:error, Error.ch_unavailable(__MODULE__, {:exit, e})}
  end

  defp row(r, mask?) do
    [id, ts, received, user, distinct, anon, app, session, consent | rest] = r
    [purposes, policy, banner, source, gpc, tcf, region, mode] = rest
    # `mask?` is true or the Op's MapSet of PII keys (`Ket.Ops` pii_mask): any truthy value masks
    pii = fn v -> if mask? || v == "", do: nil, else: v end

    %{
      id: id,
      ts: DateTime.from_unix!(ts, :millisecond),
      received_at: DateTime.from_unix!(received, :millisecond),
      user_id: user,
      distinct_id: pii.(distinct),
      anonymous_id: pii.(anon),
      app_user_id: pii.(app),
      session_id: session,
      consent: consent,
      granted: for({p, bit} <- @purposes, Bitwise.band(consent, bit) != 0, do: Atom.to_string(p)),
      purposes: decode(purposes),
      policy_version: blank(policy),
      banner_version: blank(banner),
      source: blank(source),
      gpc: gpc == 1,
      tcf: if(String.valid?(tcf), do: blank(tcf)),
      region: blank(region),
      mode: blank(mode)
    }
  end

  defp blank(""), do: nil
  defp blank(v), do: v

  defp decode(json) do
    case Jason.decode(json) do
      {:ok, %{} = m} -> m
      _ -> %{}
    end
  end

  defp encode_cursor(%{ts: ts, id: id}),
    do: Base.url_encode64("#{DateTime.to_unix(ts, :millisecond)}:#{id}", padding: false)

  defp cursor(nil), do: {:ok, nil}

  defp cursor(s) when is_binary(s) do
    with {:ok, raw} <- Base.url_decode64(s, padding: false),
         [ms, id] <- String.split(raw, ":", parts: 2),
         {at, ""} <- Integer.parse(ms),
         {:ok, uuid} <- Ecto.UUID.cast(id) do
      {:ok, {at, uuid}}
    else
      _ -> {:error, Error.new(:invalid_input, "invalid after cursor")}
    end
  end

  defp ms(%DateTime{} = at), do: DateTime.to_unix(at, :millisecond)

  # without pii:read the ids are masked, so a `user` filter would still answer "has this id consented?"
  defp user_filter(user, mask?) when is_binary(user) and mask? not in [nil, false],
    do: {:error, Error.new(:forbidden, "filtering by user needs pii:read")}

  defp user_filter(_user, _mask?), do: :ok

  defp env_uuid(env_id) do
    with {:ok, bin} <- Ket.ID.decode(env_id, "env"), {:ok, uuid} <- Ecto.UUID.load(bin) do
      {:ok, uuid}
    else
      _ -> {:error, Error.new(:invalid_id, "invalid environment id")}
    end
  end

  defp database(opts) do
    db = Keyword.get(opts, :database, "ket")
    if db =~ @ident, do: {:ok, db}, else: {:error, Error.new(:internal, "invalid database name")}
  end
end
