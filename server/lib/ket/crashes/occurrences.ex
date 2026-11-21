defmodule Ket.Crashes.Occurrences do
  @moduledoc """
  Reads the raw, ungrouped crash occurrences of an environment from ClickHouse `crash_occurrences` (06 §2.12.1)
  until grouping and issues (#87) exist: `list/3` (newest first, keyset pagination) and `get/3` (one occurrence
  with its normalized payload). Every value is a bound parameter; the database name is checked against `@ident`.
  `FINAL` collapses a retried insert that is not merged yet.

  `opts`: `:conn` (default `Ket.CH.Read`), `:database` (default `ket`), `:mask_pii` (true: `distinct_id` and the
  payload's `user` ids become nil, for callers without `pii:read`, 06 §5.4.3).
  """

  alias Ket.Error

  @ident ~r/\A[A-Za-z_][A-Za-z0-9_]{0,62}\z/
  @max_limit 200

  @columns """
  toString(uuid), toUnixTimestamp64Milli(ts), toUnixTimestamp64Milli(received_at), release, platform, level,
  handled, exception_type, message, os, os_version, device_model, app_version, distinct_id, toString(user_id),
  toString(session_id), identity_verified
  """

  @doc """
  Occurrences of `env_id`, newest `ts` first. `filters`: `from` / `to` (DateTime, `[from, to)` of `ts`),
  `platform`, `level`, `release`, `limit` (1..200, default 50), `after` (the previous page's `next`).
  `{:ok, %{occurrences: [...], next: cursor | nil}}`.
  """
  @spec list(String.t(), map(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def list(env_id, filters, opts \\ []) do
    limit = min(filters[:limit] || 50, @max_limit)

    with {:ok, env} <- env_uuid(env_id),
         {:ok, db} <- database(opts),
         {:ok, cursor} <- cursor(filters[:after]) do
      {conds, params} =
        [
          {filters[:from], "ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC')", "from", &ms/1},
          {filters[:to], "ts < fromUnixTimestamp64Milli({to:Int64}, 'UTC')", "to", &ms/1},
          {filters[:platform], "platform = {platform:String}", "platform", & &1},
          {filters[:level], "level = {level:String}", "level", & &1},
          {filters[:release], "release = {release:String}", "release", & &1}
        ]
        |> Enum.reject(fn {v, _, _, _} -> is_nil(v) end)
        |> Enum.reduce({[], %{"env" => env}}, fn {v, clause, name, cast}, {cs, p} ->
          {[clause | cs], Map.put(p, name, cast.(v))}
        end)

      {conds, params} = seek(cursor, conds, params)

      where = Enum.join(["env_id = {env:UUID}" | conds], " AND ")

      sql = """
      SELECT #{select()} FROM #{db}.crash_occurrences FINAL WHERE #{where}
      ORDER BY ts DESC, uuid DESC LIMIT {limit:UInt32}
      """

      with {:ok, rows} <- query(opts, sql, Map.put(params, "limit", limit + 1)),
           do: {:ok, page(rows, limit, opts)}
    end
  end

  defp page(rows, limit, opts) do
    page = rows |> Enum.take(limit) |> Enum.map(&row(&1, opts))
    next = if length(rows) > limit, do: encode_cursor(List.last(page))
    %{occurrences: page, next: next}
  end

  defp seek(nil, conds, params), do: {conds, params}

  defp seek({at, uuid}, conds, params),
    do:
      {["(ts, uuid) < (fromUnixTimestamp64Milli({c_ts:Int64}, 'UTC'), {c_id:UUID})" | conds],
       Map.merge(params, %{"c_ts" => at, "c_id" => uuid})}

  @doc "One occurrence of `env_id` by its event id (UUID), with `payload` (the normalized event)."
  @spec get(String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def get(env_id, id, opts \\ []) do
    with {:ok, env} <- env_uuid(env_id),
         {:ok, db} <- database(opts),
         {:ok, uuid} <- uuid(id) do
      sql = """
      -- hex: `Ch` decodes String columns as UTF-8 (invalid bytes replaced), the zstd payload is binary
      SELECT #{select()}, hex(payload) FROM #{db}.crash_occurrences FINAL
      WHERE env_id = {env:UUID} AND uuid = {id:UUID} LIMIT 1
      """

      case query(opts, sql, %{"env" => env, "id" => uuid}) do
        {:ok, [r]} ->
          {fields, [payload]} = Enum.split(r, -1)
          {:ok, Map.put(row(fields, opts), :payload, payload(payload, opts))}

        {:ok, []} ->
          {:error, Error.new(:not_found, "crash occurrence not found")}

        error ->
          error
      end
    end
  end

  defp select, do: String.trim(@columns)

  defp query(opts, sql, params) do
    case Ch.query(Keyword.get(opts, :conn, Ket.CH.Read), sql, params) do
      {:ok, %{rows: rows}} -> {:ok, rows}
      {:error, _} -> {:error, Error.new(:unavailable, "analytics store unavailable")}
    end
  catch
    :exit, _ -> {:error, Error.new(:unavailable, "analytics store unavailable")}
  end

  defp row(
         [
           id,
           ts,
           received,
           release,
           platform,
           level,
           handled,
           type,
           message,
           os,
           os_v,
           model,
           app_v,
           distinct,
           user,
           session,
           verified
         ],
         opts
       ) do
    %{
      id: id,
      ts: DateTime.from_unix!(ts, :millisecond),
      received_at: DateTime.from_unix!(received, :millisecond),
      release: release,
      platform: platform,
      level: level,
      handled: handled == 1,
      exception_type: type,
      message: message,
      os: os,
      os_version: os_v,
      device_model: model,
      app_version: app_v,
      distinct_id: if(opts[:mask_pii], do: nil, else: distinct),
      user_id: user,
      session_id: session,
      identity_verified: verified == 1
    }
  end

  defp payload(hex, opts) do
    event =
      case hex
           |> Base.decode16!()
           |> :zstd.decompress()
           |> IO.iodata_to_binary()
           |> Jason.decode() do
        {:ok, %{} = e} -> e
        _ -> %{}
      end

    if opts[:mask_pii] and is_map(event["user"]),
      do: Map.put(event, "user", Map.new(event["user"], fn {k, _} -> {k, nil} end)),
      else: event
  rescue
    _ -> %{}
  end

  defp encode_cursor(%{ts: ts, id: id}),
    do: Base.url_encode64("#{DateTime.to_unix(ts, :millisecond)}:#{id}", padding: false)

  defp cursor(nil), do: {:ok, nil}

  defp cursor(s) when is_binary(s) do
    with {:ok, raw} <- Base.url_decode64(s, padding: false),
         [ms, id] <- String.split(raw, ":", parts: 2),
         {at, ""} <- Integer.parse(ms),
         {:ok, uuid} <- uuid(id) do
      {:ok, {at, uuid}}
    else
      _ -> {:error, Error.new(:invalid_input, "invalid after cursor")}
    end
  end

  defp uuid(s) do
    case Ecto.UUID.cast(s) do
      {:ok, u} -> {:ok, u}
      :error -> {:error, Error.new(:not_found, "crash occurrence not found")}
    end
  end

  defp ms(%DateTime{} = at), do: DateTime.to_unix(at, :millisecond)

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
