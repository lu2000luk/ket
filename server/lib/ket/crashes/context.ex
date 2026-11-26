defmodule Ket.Crashes.Context do
  @moduledoc """
  The issue detail context of one crash occurrence (06 §2.8, Op `crashes.context`):

    * `breadcrumbs`: the SDK ring buffer (≤ 100, oldest first) as stored in the normalized payload;
    * `events_before` ("Before the crash"): the session's `events` in `[ts - 5 min, ts]`, newest first, at most
      200 (the user's events when the crash has no session; none without either), the crash's own `$crash` left out;
    * `flags` ("Flags at crash time"): the SDK's `$active_flags` (`extra.$active_flags`, `{key: variant}` of the
      flags read in the session, ≤ 50; the pipeline keeps it as the payload's `flags`) and the latest variant per flag
      from `flag_exposures` of the crash's user on the crash day and the day before, first exposed before `ts`;
      each joined to the flag definition and its environment version (`Ket.Flags.Store.versions_at/3`): `version`
      is the exposed `flag_version` when there is one, else the env revision in force at `ts`;
    * `ai` ("AI context"): the event's `ai.conversation_id` / `message_id` and the user's latest `ai_requests` row
      in `[ts - 5 min, ts]` (`air_` id).

  Every value is a bound parameter; the database name is checked. `opts`: `:conn`, `:database`, `:mask_pii` (passed to
  `Ket.Crashes.Occurrences.get/3`: breadcrumbs lose their `data`).
  """

  alias Ket.Crashes.Occurrences
  alias Ket.Error
  alias Ket.Flags.Store

  @ident ~r/\A[A-Za-z_][A-Za-z0-9_]{0,62}\z/
  @window_ms 5 * 60_000
  @max_events 200
  @max_flags 50
  @zero "00000000-0000-0000-0000-000000000000"

  @doc "The context of occurrence `id` (event UUID) of `env_id`."
  @spec get(String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, Error.t()}
  def get(env_id, id, opts \\ []) do
    with {:ok, occ} <- Occurrences.get(env_id, id, opts),
         {:ok, db} <- database(opts),
         {:ok, env} <- env_uuid(env_id),
         q = %{opts: opts, db: db, env: env, occ: occ, to: DateTime.to_unix(occ.ts, :millisecond)},
         {:ok, events} <- events_before(q),
         {:ok, exposures} <- exposures(q),
         {:ok, request} <- ai_request(q) do
      payload = occ.payload

      {:ok,
       %{
         id: occ.id,
         ts: occ.ts,
         breadcrumbs: list(payload["breadcrumbs"]),
         events_before: events,
         flags: flags(env_id, active_flags(payload), exposures, occ.ts),
         ai: ai(payload["ai"], request)
       }}
    end
  end

  @doc """
  The `$active_flags` of a normalized crash event as `%{key => variant}` (at most 50, keys ≤ 200 B, string, boolean
  or number variants as strings): the payload's `flags` when the pipeline kept them, else `extra.$active_flags`.
  """
  @spec active_flags(map()) :: %{String.t() => String.t()}
  def active_flags(event) do
    extra = if is_map(event["extra"]), do: event["extra"]["$active_flags"]

    case event["flags"] || extra do
      %{} = m ->
        m
        |> Enum.flat_map(fn {k, v} -> flag_pair(k, v) end)
        |> Enum.sort()
        |> Enum.take(@max_flags)
        |> Map.new()

      _ ->
        %{}
    end
  end

  defp flag_pair(k, v) when is_binary(k) and byte_size(k) in 1..200 do
    case v do
      v when is_binary(v) -> [{k, String.slice(v, 0, 200)}]
      v when is_boolean(v) or is_number(v) -> [{k, to_string(v)}]
      _ -> []
    end
  end

  defp flag_pair(_k, _v), do: []

  defp list(l) when is_list(l), do: l
  defp list(_), do: []

  # -- before the crash

  defp events_before(%{occ: occ} = q) do
    case subject(occ) do
      nil ->
        {:ok, []}

      {col, who} ->
        sql = """
        SELECT toString(uuid), event, toUnixTimestamp64Milli(ts), pathname FROM #{q.db}.events
        WHERE env_id = {env:UUID} AND #{col} = {who:UUID} AND uuid != {self:UUID}
          AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC')
          AND ts <= fromUnixTimestamp64Milli({to:Int64}, 'UTC')
        ORDER BY ts DESC LIMIT {limit:UInt32}
        """

        params = %{
          "env" => q.env,
          "who" => who,
          "self" => occ.id,
          "from" => q.to - @window_ms,
          "to" => q.to,
          "limit" => @max_events
        }

        with {:ok, rows} <- query(q.opts, sql, params) do
          {:ok,
           for [uuid, event, ts, path] <- rows do
             %{
               uuid: uuid,
               event: event,
               ts: DateTime.from_unix!(ts, :millisecond),
               pathname: path
             }
           end}
        end
    end
  end

  # the column is a constant chosen here, never input
  defp subject(%{session_id: s}) when is_binary(s) and s != @zero, do: {"session_id", s}
  defp subject(%{user_id: u}) when is_binary(u) and u != @zero, do: {"user_id", u}
  defp subject(_), do: nil

  # -- flags at crash time

  defp exposures(%{occ: %{user_id: u}} = q) when is_binary(u) and u != @zero do
    sql = """
    SELECT flag_key, argMax(variant, first_ts), max(flag_version), toUnixTimestamp64Milli(max(first_ts))
    FROM #{q.db}.flag_exposures
    WHERE env_id = {env:UUID} AND user_id = {user:UUID}
      AND day >= toDate(fromUnixTimestamp64Milli({to:Int64}, 'UTC')) - 1
      AND day <= toDate(fromUnixTimestamp64Milli({to:Int64}, 'UTC'))
      AND first_ts <= fromUnixTimestamp64Milli({to:Int64}, 'UTC')
    GROUP BY flag_key ORDER BY flag_key LIMIT {limit:UInt32}
    """

    with {:ok, rows} <-
           query(q.opts, sql, %{"env" => q.env, "user" => u, "to" => q.to, "limit" => @max_flags}) do
      {:ok, Map.new(rows, fn [k, v, ver, at] -> {k, {v, ver, at}} end)}
    end
  end

  defp exposures(_q), do: {:ok, %{}}

  defp flags(env_id, active, exposures, ts) do
    keys = Enum.uniq(Map.keys(active) ++ Map.keys(exposures)) |> Enum.sort()
    defs = Store.versions_at(env_id, keys, ts)

    for key <- keys do
      d = Map.get(defs, key, %{})
      {exp_variant, exp_version, exp_at} = Map.get(exposures, key, {nil, nil, nil})

      %{
        key: key,
        variant: Map.get(active, key) || exp_variant,
        source: source(Map.has_key?(active, key), exp_variant != nil),
        exposed_variant: exp_variant,
        exposed_at: exp_at && DateTime.from_unix!(exp_at, :millisecond),
        flag_id: d[:flag_id],
        name: d[:name],
        version: if(exp_version && exp_version > 0, do: exp_version, else: d[:version_at]),
        current_version: d[:version]
      }
    end
  end

  defp source(true, true), do: "sdk+exposure"
  defp source(true, false), do: "sdk"
  defp source(false, _), do: "exposure"

  # -- AI context

  defp ai_request(%{occ: %{user_id: u}} = q) when is_binary(u) and u != @zero do
    sql = """
    SELECT toString(uuid), conversation_id, toUnixTimestamp64Milli(ts) FROM #{q.db}.ai_requests
    WHERE env_id = {env:UUID} AND user_id = {user:UUID}
      AND ts >= fromUnixTimestamp64Milli({from:Int64}, 'UTC')
      AND ts <= fromUnixTimestamp64Milli({to:Int64}, 'UTC')
    ORDER BY ts DESC LIMIT 1
    """

    params = %{"env" => q.env, "user" => u, "from" => q.to - @window_ms, "to" => q.to}

    case query(q.opts, sql, params) do
      {:ok, [[uuid, conv, ts]]} ->
        {:ok,
         %{
           id: Ket.ID.encode("air", Ecto.UUID.dump!(uuid)),
           conversation_id: if(conv == "", do: nil, else: conv),
           ts: DateTime.from_unix!(ts, :millisecond)
         }}

      {:ok, []} ->
        {:ok, nil}

      error ->
        error
    end
  end

  defp ai_request(_q), do: {:ok, nil}

  defp ai(link, request) do
    link = if is_map(link), do: link, else: %{}

    %{
      conversation_id: link["conversation_id"],
      message_id: link["message_id"],
      preceding_request: request
    }
  end

  # -- ClickHouse

  defp query(opts, sql, params) do
    case Ket.Analytics.query({sql, params}, conn: Keyword.get(opts, :conn, :read)) do
      {:ok, %{rows: rows}} -> {:ok, rows}
      {:error, e} -> {:error, Error.ch_unavailable(__MODULE__, e)}
    end
  catch
    :exit, e -> {:error, Error.ch_unavailable(__MODULE__, {:exit, e})}
  end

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
